import Foundation
import SwiftUI
import AVFoundation
import Network
import LocalAuthentication
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Voice Recorder (M4A / AAC via AVAudioRecorder)

@MainActor
public final class MobileVoiceRecorder: ObservableObject {
    @Published public var isRecording: Bool = false
    @Published public var recordingSeconds: Int = 0
    @Published public var lastError: String? = nil

    private var recorder: AVAudioRecorder?
    private var outputURL: URL?
    private var timer: Timer?

    public init() {}

    public func startRecording() {
        lastError = nil
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .undetermined:
            session.requestRecordPermission { [weak self] granted in
                Task { @MainActor [weak self] in
                    if granted {
                        self?.beginRecorderSession()
                    } else {
                        self?.lastError = "Microphone permission denied in Settings."
                    }
                }
            }
            return
        case .denied:
            lastError = "Microphone permission denied in Settings."
            return
        case .granted:
            beginRecorderSession()
        @unknown default:
            beginRecorderSession()
        }
        #else
        beginRecorderSession()
        #endif
    }

    private func beginRecorderSession() {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
        } catch {
            lastError = "Audio session error: \(error.localizedDescription)"
            return
        }
        #endif

        let dir = FileManager.default.temporaryDirectory
        let url = dir.appendingPathComponent("wechat_voice_\(Int(Date().timeIntervalSince1970)).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44100.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]

        do {
            let rec = try AVAudioRecorder(url: url, settings: settings)
            guard rec.prepareToRecord(), rec.record() else {
                lastError = "Failed to start audio recorder."
                return
            }
            self.recorder = rec
            self.outputURL = url
            self.recordingSeconds = 0
            self.isRecording = true
            self.timer?.invalidate()
            self.timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.recordingSeconds += 1
                }
            }
        } catch {
            lastError = "Recorder error: \(error.localizedDescription)"
        }
    }

    public func stopRecording() -> URL? {
        timer?.invalidate()
        timer = nil
        recorder?.stop()
        recorder = nil
        isRecording = false
        let url = outputURL
        outputURL = nil
        return url
    }

    public func cancelRecording() {
        if let url = stopRecording() {
            try? FileManager.default.removeItem(at: url)
        }
        recordingSeconds = 0
    }
}

// MARK: - Inline Audio Player (AVAudioPlayer)

@MainActor
public final class MobileAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published public var playingMessageId: String? = nil
    @Published public var isPlaying: Bool = false
    @Published public var currentTime: TimeInterval = 0
    @Published public var duration: TimeInterval = 0

    private var player: AVAudioPlayer?
    private var progressTimer: Timer?

    public override init() {
        super.init()
    }

    public func togglePlay(url: URL, messageId: String) {
        if playingMessageId == messageId, isPlaying {
            stop()
            return
        }
        play(url: url, messageId: messageId)
    }

    public func play(url: URL, messageId: String) {
        stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.prepareToPlay()
            if p.play() {
                self.player = p
                self.playingMessageId = messageId
                self.duration = p.duration
                self.currentTime = 0
                self.isPlaying = true
                self.progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, let p = self.player else { return }
                        self.currentTime = p.currentTime
                    }
                }
            }
        } catch {
            stop()
        }
    }

    public func stop() {
        progressTimer?.invalidate()
        progressTimer = nil
        player?.stop()
        player = nil
        isPlaying = false
        playingMessageId = nil
        currentTime = 0
        duration = 0
    }

    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.stop()
        }
    }
}

// MARK: - Bonjour LAN Discovery (_wechat-relay._tcp via NWBrowser)

@MainActor
public final class MobileBonjourBrowser: ObservableObject {
    @Published public var discoveredRelays: [MobileDiscoveredRelay] = []
    @Published public var isSearching: Bool = false

    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "com.hongkongkiwi.wechatmobile.bonjour")
    private var activeResolvers: [String: NWConnection] = [:]

    public init() {}

    public func startBrowsing() {
        stopBrowsing()
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_wechat-relay._tcp", domain: nil)
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: descriptor, using: params)

        b.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                switch state {
                case .ready:
                    self?.isSearching = true
                case .failed, .cancelled:
                    self?.isSearching = false
                default:
                    break
                }
            }
        }

        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                self?.handleBrowseResults(results)
            }
        }

        self.browser = b
        b.start(queue: queue)
        isSearching = true
    }

    public func stopBrowsing() {
        browser?.cancel()
        browser = nil
        for (_, conn) in activeResolvers {
            conn.cancel()
        }
        activeResolvers.removeAll()
        isSearching = false
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        var currentIds = Set<String>()
        for result in results {
            guard case let .service(name, type, domain, _) = result.endpoint else { continue }
            let id = "\(name).\(type).\(domain)"
            currentIds.insert(id)

            var useTLS = false
            var port: UInt16 = 8765
            if case let .bonjour(txt) = result.metadata {
                if let tlsVal = txt.dictionary["tls"], tlsVal == "1" || tlsVal.lowercased() == "true" {
                    useTLS = true
                }
                if let portStr = txt.dictionary["port"], let parsedPort = UInt16(portStr) {
                    port = parsedPort
                }
            }

            // Immediately add fallback .local entry, then refine with resolved IP/port
            let sanitized = name.replacingOccurrences(of: " ", with: "-")
            let fallbackHost = "\(sanitized).local"
            upsertRelay(MobileDiscoveredRelay(id: id, name: name, host: fallbackHost, port: port, useTLS: useTLS))

            resolveEndpoint(id: id, name: name, endpoint: result.endpoint, useTLS: useTLS, fallbackPort: port)
        }
        discoveredRelays.removeAll { !currentIds.contains($0.id) }
    }

    private func resolveEndpoint(id: String, name: String, endpoint: NWEndpoint, useTLS: Bool, fallbackPort: UInt16) {
        if activeResolvers[id] != nil { return }
        let conn = NWConnection(to: endpoint, using: .tcp)
        activeResolvers[id] = conn
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let remote = conn.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = remote {
                    let hostStr: String
                    switch host {
                    case .ipv4(let addr):
                        hostStr = "\(addr)"
                    case .ipv6(let addr):
                        hostStr = "[\(addr)]"
                    case .name(let hostname, _):
                        hostStr = hostname
                    @unknown default:
                        hostStr = "\(host)"
                    }
                    let cleanHost = hostStr.components(separatedBy: "%").first ?? hostStr
                    let resolvedPort = port.rawValue
                    Task { @MainActor [weak self] in
                        self?.upsertRelay(MobileDiscoveredRelay(
                            id: id,
                            name: name,
                            host: cleanHost,
                            port: resolvedPort > 0 ? resolvedPort : fallbackPort,
                            useTLS: useTLS
                        ))
                        self?.activeResolvers.removeValue(forKey: id)?.cancel()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.activeResolvers.removeValue(forKey: id)?.cancel()
                    }
                }
            case .failed, .cancelled:
                Task { @MainActor [weak self] in
                    self?.activeResolvers.removeValue(forKey: id)
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func upsertRelay(_ relay: MobileDiscoveredRelay) {
        if let idx = discoveredRelays.firstIndex(where: { $0.id == relay.id }) {
            discoveredRelays[idx] = relay
        } else {
            discoveredRelays.append(relay)
        }
    }
}

// MARK: - FaceID / TouchID App Lock Manager (LocalAuthentication)

@MainActor
public final class MobileAppLockManager: ObservableObject {
    private static let enabledKey = "wechat_mobile_biometric_lock_enabled_v1"

    @Published public var isLockEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isLockEnabled, forKey: Self.enabledKey)
            if !isLockEnabled {
                isLocked = false
            }
        }
    }
    @Published public var isLocked: Bool = false
    @Published public var authError: String? = nil

    public init() {
        let enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        self.isLockEnabled = enabled
        self.isLocked = enabled
    }

    public var biometryLabel: String {
        let ctx = LAContext()
        var err: NSError?
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
        switch ctx.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "Passcode / Biometrics"
        }
    }

    public var biometryIcon: String {
        let ctx = LAContext()
        var err: NSError?
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
        switch ctx.biometryType {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        default: return "lock.shield"
        }
    }

    public func lockIfEnabled() {
        if isLockEnabled {
            isLocked = true
        }
    }

    public func authenticate() async {
        guard isLocked else { return }
        authError = nil
        let ctx = LAContext()
        ctx.localizedCancelTitle = "Cancel"
        var error: NSError?
        let policy: LAPolicy = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
            ? .deviceOwnerAuthenticationWithBiometrics
            : .deviceOwnerAuthentication

        guard ctx.canEvaluatePolicy(policy, error: &error) else {
            // Simulator or device without passcode/biometrics: allow unlock with notice
            isLocked = false
            return
        }

        do {
            let ok = try await ctx.evaluatePolicy(policy, localizedReason: "Unlock WeChat Relay")
            if ok {
                isLocked = false
                authError = nil
            }
        } catch {
            authError = error.localizedDescription
        }
    }
}

// MARK: - Local Notifications Helper (UNUserNotificationCenter)

@MainActor
public final class MobileNotificationHelper {
    public static let shared = MobileNotificationHelper()
    private var didRequestPermission = false

    private var hasAppBundle: Bool {
        Bundle.main.bundleIdentifier != nil
    }

    public func requestPermissionIfNeeded() {
        guard hasAppBundle, !didRequestPermission else { return }
        didRequestPermission = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    public var isAppBackgrounded: Bool {
        #if canImport(UIKit)
        return UIApplication.shared.applicationState != .active
        #else
        return false
        #endif
    }

    public func postIncomingMessageNotification(title: String, body: String, chatName: String) {
        guard hasAppBundle else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["chat_name": chatName]
        let req = UNNotificationRequest(
            identifier: "wechat-msg-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req)
    }
}

// MARK: - Offline Disk Cache Store (Per-Account JSON in Caches)

public enum MobileOfflineCacheStore {
    private static func cacheFileURL(for accountId: UUID) -> URL? {
        guard let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = cachesDir.appendingPathComponent("WeChatMobileCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(accountId.uuidString).json")
    }

    public static func load(accountId: UUID) -> MobileOfflineCachePayload? {
        guard let url = cacheFileURL(for: accountId),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(MobileOfflineCachePayload.self, from: data)
    }

    public static func save(_ payload: MobileOfflineCachePayload, accountId: UUID) {
        guard let url = cacheFileURL(for: accountId),
              let data = try? JSONEncoder().encode(payload) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }

    public static func clear(accountId: UUID) {
        guard let url = cacheFileURL(for: accountId) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
