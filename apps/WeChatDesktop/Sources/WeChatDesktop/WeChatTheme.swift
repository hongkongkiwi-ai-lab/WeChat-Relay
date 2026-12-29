import AppKit
import AVFoundation
import SwiftUI

// MARK: - Display & Accessibility Settings (Cmd+ / Cmd- / Cmd0 Font Scaling)

@MainActor
final class WeChatDisplaySettings: ObservableObject {
    static let shared = WeChatDisplaySettings()
    static let minScale: CGFloat = 0.80
    static let maxScale: CGFloat = 2.00
    static let step: CGFloat = 0.10

    @Published var fontScale: CGFloat {
        didSet {
            let clamped = Self.clamp(fontScale)
            if clamped != fontScale {
                fontScale = clamped
                return
            }
            UserDefaults.standard.set(Double(clamped), forKey: "wechat_font_scale")
        }
    }

    private init() {
        let saved = UserDefaults.standard.double(forKey: "wechat_font_scale")
        self.fontScale = saved > 0 ? Self.clamp(CGFloat(saved)) : 1.0
    }

    static func clamp(_ value: CGFloat) -> CGFloat {
        let rounded = (value * 100).rounded() / 100
        return min(maxScale, max(minScale, rounded))
    }

    func zoomIn() {
        fontScale = Self.clamp(fontScale + Self.step)
    }

    func zoomOut() {
        fontScale = Self.clamp(fontScale - Self.step)
    }

    func resetZoom() {
        fontScale = 1.0
    }

    var percentageLabel: String {
        "\(Int((fontScale * 100).rounded()))%"
    }
}

private struct WeChatFontScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1.0
}

extension EnvironmentValues {
    var wechatFontScale: CGFloat {
        get { self[WeChatFontScaleKey.self] }
        set { self[WeChatFontScaleKey.self] = newValue }
    }
}

struct WeChatScaledFontModifier: ViewModifier {
    @Environment(\.wechatFontScale) private var scale
    let size: CGFloat
    let weight: Font.Weight
    let design: Font.Design

    func body(content: Content) -> some View {
        content.font(.system(size: (size * scale).rounded(.toNearestOrAwayFromZero), weight: weight, design: design))
    }
}

extension View {
    func actionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            self.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    func wechatFont(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(WeChatScaledFontModifier(size: size, weight: weight, design: design))
    }
}

// MARK: - Distinct WeChat Relay Brand Logo (Deep Teal-Emerald + Chat Bubbles + Relay Waves)

struct WeChatRelayLogoView: View {
    var size: CGFloat = 48

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.05, green: 0.68, blue: 0.56),
                            Color(red: 0.06, green: 0.36, blue: 0.44),
                            Color(red: 0.06, green: 0.18, blue: 0.29)
                        ],
                        startPoint: .topTrailing,
                        endPoint: .bottomLeading
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                        .stroke(Color.white.opacity(0.18), lineWidth: max(0.8, size * 0.02))
                )

            // Back chat bubble (mint-cyan)
            Ellipse()
                .fill(Color(red: 0.62, green: 0.96, blue: 0.88).opacity(0.92))
                .frame(width: size * 0.46, height: size * 0.36)
                .offset(x: -size * 0.12, y: -size * 0.06)

            // Front chat bubble (pure white)
            Ellipse()
                .fill(Color.white.opacity(0.97))
                .frame(width: size * 0.42, height: size * 0.33)
                .offset(x: size * 0.10, y: size * 0.11)

            // Relay signal arcs at top-right
            Circle()
                .trim(from: 0.72, to: 0.98)
                .stroke(Color(red: 0.42, green: 0.98, blue: 0.76), style: StrokeStyle(lineWidth: max(1.2, size * 0.045), lineCap: .round))
                .frame(width: size * 0.34, height: size * 0.34)
                .offset(x: size * 0.14, y: -size * 0.16)

            Circle()
                .trim(from: 0.72, to: 0.98)
                .stroke(Color(red: 0.42, green: 0.98, blue: 0.76).opacity(0.65), style: StrokeStyle(lineWidth: max(1.0, size * 0.038), lineCap: .round))
                .frame(width: size * 0.52, height: size * 0.52)
                .offset(x: size * 0.14, y: -size * 0.16)

            // Front bubble eyes
            Circle()
                .fill(Color(red: 0.06, green: 0.32, blue: 0.40))
                .frame(width: size * 0.075, height: size * 0.075)
                .offset(x: size * 0.03, y: size * 0.11)
            Circle()
                .fill(Color(red: 0.06, green: 0.32, blue: 0.40))
                .frame(width: size * 0.075, height: size * 0.075)
                .offset(x: size * 0.17, y: size * 0.11)
        }
        .frame(width: size, height: size)
        .accessibilityLabel("WeChat Relay Logo")
    }
}

// MARK: - Official macOS WeChat 4.x Adaptive Color Palette

enum WeChatTheme {
    /// Official WeChat signature green (#07C160)
    static let green = Color(red: 0.027, green: 0.757, blue: 0.376)
    static let greenHover = Color(red: 0.024, green: 0.678, blue: 0.337)

    /// Contrast for white counts on unread badges.
    static let badgeRed = Color(red: 0.79, green: 0.14, blue: 0.20)

    static let linkBlue = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.62, green: 0.78, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0.17, green: 0.31, blue: 0.55, alpha: 1)
    })

    static let chatSelection = Color(red: 0.0, green: 0.45, blue: 0.28)
    static let actionText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.26, green: 0.86, blue: 0.61, alpha: 1)
            : NSColor(srgbRed: 0.0, green: 0.39, blue: 0.23, alpha: 1)
    })

    static let metadata = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.76, alpha: 1)
            : NSColor(white: 0.34, alpha: 1)
    })

    /// Left icon rail background
    static let railBackground = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.255, green: 0.26, blue: 0.265, alpha: 1)
            : NSColor(red: 0.18, green: 0.18, blue: 0.18, alpha: 1)
    })

    /// Sidebar chat list background
    static let sidebarBackground = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.18, green: 0.18, blue: 0.185, alpha: 1)
            : NSColor(red: 0.933, green: 0.933, blue: 0.933, alpha: 1)
    })

    /// Sidebar search bar fill
    static let searchFieldBackground = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.27, green: 0.27, blue: 0.28, alpha: 1)
            : NSColor(red: 0.886, green: 0.886, blue: 0.886, alpha: 1)
    })

    /// Selected chat row background (#C8C8C8 / #D6D6D6 light, #333333 dark)
    static let selectedRow = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.23, green: 0.23, blue: 0.23, alpha: 1)
            : NSColor(red: 0.84, green: 0.84, blue: 0.84, alpha: 1)
    })

    /// Pinned chat row tint
    static let pinnedRow = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.23, green: 0.23, blue: 0.24, alpha: 1)
            : NSColor(red: 0.90, green: 0.90, blue: 0.90, alpha: 1)
    })

    /// Main chat canvas background
    static let chatCanvas = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.12, green: 0.12, blue: 0.125, alpha: 1)
            : NSColor(red: 0.961, green: 0.961, blue: 0.961, alpha: 1)
    })

    /// Composer / top header bar background
    static let headerBackground = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.115, green: 0.115, blue: 0.115, alpha: 1)
            : NSColor(red: 0.961, green: 0.961, blue: 0.961, alpha: 1)
    })

    /// Self message bubble
    static let selfBubble = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.20, green: 0.81, blue: 0.56, alpha: 1)
            : NSColor(red: 0.584, green: 0.925, blue: 0.412, alpha: 1)
    })

    /// Other message bubble (#FFFFFF light / #2C2C2C dark)
    static let otherBubble = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.173, green: 0.173, blue: 0.173, alpha: 1)
            : NSColor.white
    })

    /// Quoted reply chip background
    static let quoteChip = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.18, green: 0.18, blue: 0.18, alpha: 1)
            : NSColor(red: 0.90, green: 0.90, blue: 0.90, alpha: 1)
    })

    /// Subtle divider line
    static let divider = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.08)
            : NSColor(white: 0.0, alpha: 0.08)
    })

    /// Card / surface background (Contacts profile, Favorites, Moments comments)
    static let surface = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.145, green: 0.145, blue: 0.145, alpha: 1)
            : NSColor.white
    })

    static let subtleSurface = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.16, green: 0.16, blue: 0.16, alpha: 1)
            : NSColor(red: 0.968, green: 0.968, blue: 0.968, alpha: 1)
    })
}

// MARK: - Real Contact Avatar Cache (served from wechat-relay /api/v1/avatars)

@MainActor
final class AvatarCache: ObservableObject {
    static let shared = AvatarCache()

    @Published private(set) var images: [String: NSImage] = [:]
    private var inFlight: Set<String> = []
    private var lastMissAt: [String: Date] = [:]
    private var relayURL: String = ProcessInfo.processInfo.environment["WECHAT_RELAY_URL"]
        ?? UserDefaults.standard.string(forKey: "wechat_relay_url")
        ?? "http://127.0.0.1:8765"
    private var token: String = ProcessInfo.processInfo.environment["WECHAT_RELAY_TOKEN"]
        ?? UserDefaults.standard.string(forKey: "wechat_relay_token")
        ?? ""

    func configure(relayURL: String, token: String) {
        let normalized = relayURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if self.relayURL != normalized || self.token != token {
            self.relayURL = normalized
            self.token = token
            self.lastMissAt.removeAll()
        }
    }

    func image(for name: String) -> NSImage? {
        images[name.trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    func loadIfNeeded(name: String) {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, images[key] == nil, !inFlight.contains(key) else { return }
        if let missed = lastMissAt[key], Date().timeIntervalSince(missed) < 30 { return }

        guard var comps = URLComponents(string: "\(relayURL)/api/v1/avatars") else { return }
        var items = [URLQueryItem(name: "name", value: key)]
        if !token.isEmpty {
            items.append(URLQueryItem(name: "token", value: token))
        }
        comps.queryItems = items
        guard let url = comps.url else { return }

        inFlight.insert(key)
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        Task {
            defer { self.inFlight.remove(key) }
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, http.statusCode == 200,
                   let img = NSImage(data: data) {
                    self.images[key] = img
                    self.lastMissAt.removeValue(forKey: key)
                } else {
                    self.lastMissAt[key] = Date()
                }
            } catch {
                self.lastMissAt[key] = Date()
            }
        }
    }
}

// MARK: - Official 4pt-Radius Square Avatar

struct WeChatAvatar: View {
    let name: String
    var size: CGFloat = 40
    var cornerRadius: CGFloat = 4
    var customColor: Color? = nil

    @ObservedObject private var cache = AvatarCache.shared

    private var color: Color {
        if let customColor { return customColor }
        let palette: [Color] = [
            Color(red: 0.18, green: 0.56, blue: 0.92),
            Color(red: 0.03, green: 0.72, blue: 0.44),
            Color(red: 0.93, green: 0.52, blue: 0.22),
            Color(red: 0.55, green: 0.40, blue: 0.85),
            Color(red: 0.86, green: 0.34, blue: 0.49),
            Color(red: 0.16, green: 0.68, blue: 0.68),
            Color(red: 0.35, green: 0.46, blue: 0.82),
        ]
        var hash = 5381
        for scalar in name.unicodeScalars {
            hash = ((hash << 5) &+ hash) &+ Int(scalar.value)
        }
        return palette[abs(hash) % palette.count]
    }

    private var initials: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "W" }
        return String(trimmed.prefix(1)).uppercased()
    }

    var body: some View {
        Group {
            if customColor == nil, let realImage = cache.image(for: name) {
                Image(nsImage: realImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [color, color.opacity(0.82)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Text(initials)
                        .font(.system(size: size * 0.44, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                }
                .frame(width: size, height: size)
            }
        }
        .onAppear {
            if customColor == nil {
                cache.loadIfNeeded(name: name)
            }
        }
    }
}

// MARK: - Official Pointed WeChat Bubble Shape

struct WeChatBubbleShape: Shape {
    let isSelf: Bool
    let cornerRadius: CGFloat = 5
    let tailSize: CGFloat = 6

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = cornerRadius
        let t = tailSize
        let bodyRect = isSelf
            ? CGRect(x: rect.minX, y: rect.minY, width: rect.width - t, height: rect.height)
            : CGRect(x: rect.minX + t, y: rect.minY, width: rect.width - t, height: rect.height)

        path.addRoundedRect(in: bodyRect, cornerSize: CGSize(width: r, height: r))

        // Add subtle official WeChat side pointer near top-third
        let tipY = min(bodyRect.minY + 16, bodyRect.midY)
        if isSelf {
            path.move(to: CGPoint(x: bodyRect.maxX - 1, y: tipY - 5))
            path.addLine(to: CGPoint(x: rect.maxX, y: tipY))
            path.addLine(to: CGPoint(x: bodyRect.maxX - 1, y: tipY + 5))
            path.closeSubpath()
        } else {
            path.move(to: CGPoint(x: bodyRect.minX + 1, y: tipY - 5))
            path.addLine(to: CGPoint(x: rect.minX, y: tipY))
            path.addLine(to: CGPoint(x: bodyRect.minX + 1, y: tipY + 5))
            path.closeSubpath()
        }
        return path
    }
}

// MARK: - Inline Audio Playback Controller (AVAudioPlayer)

@MainActor
final class AudioPlaybackController: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = AudioPlaybackController()

    @Published var playingMessageId: String? = nil
    @Published var progress: Double = 0
    @Published var isLoadingMessageId: String? = nil

    private var player: AVAudioPlayer?
    private var timer: Timer?

    deinit {
        timer?.invalidate()
    }

    func play(url: URL, messageId: String) {
        if playingMessageId == messageId {
            stop()
            return
        }
        stop()
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.prepareToPlay()
            guard p.play() else {
                stop()
                return
            }
            player = p
            playingMessageId = messageId
            progress = 0
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let p = self.player, p.duration > 0 else { return }
                    self.progress = p.currentTime / p.duration
                }
            }
        } catch {
            stop()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        playingMessageId = nil
        progress = 0
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.stop()
        }
    }
}
