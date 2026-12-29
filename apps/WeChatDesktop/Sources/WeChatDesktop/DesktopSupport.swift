import Foundation
import LocalAuthentication
import Network

// MARK: - Bonjour LAN Relay Discovery (_wechat-relay._tcp)

struct DiscoveredRelay: Identifiable, Equatable {
    let id: String
    let name: String
    let host: String
    let port: Int
    let url: String
}

@MainActor
final class DesktopBonjourBrowser: ObservableObject {
    @Published var discoveredRelays: [DiscoveredRelay] = []
    @Published var isScanning = false

    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "com.hongkongkiwi.wechat-relay.desktop-bonjour")
    private var activeResolutions: [String: NWConnection] = [:]

    func start() {
        stop()
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_wechat-relay._tcp", domain: nil)
        let nwBrowser = NWBrowser(for: descriptor, using: params)

        nwBrowser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isScanning = true
                case .failed, .cancelled:
                    self.isScanning = false
                default:
                    break
                }
            }
        }

        nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                self?.handleResults(results)
            }
        }

        browser = nwBrowser
        isScanning = true
        nwBrowser.start(queue: queue)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        for (_, conn) in activeResolutions {
            conn.cancel()
        }
        activeResolutions.removeAll()
        isScanning = false
    }

    private func handleResults(_ results: Set<NWBrowser.Result>) {
        var currentIds = Set<String>()
        for result in results {
            guard case let .service(name, type, domain, _) = result.endpoint else { continue }
            let id = "\(name).\(type).\(domain)"
            currentIds.insert(id)
            if discoveredRelays.contains(where: { $0.id == id }) || activeResolutions[id] != nil {
                continue
            }
            resolve(endpoint: result.endpoint, id: id, name: name)
        }
        discoveredRelays.removeAll { !currentIds.contains($0.id) }
    }

    private func resolve(endpoint: NWEndpoint, id: String, name: String) {
        let conn = NWConnection(to: endpoint, using: .tcp)
        activeResolutions[id] = conn
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                let resolved = Self.extractHostPort(from: conn.currentPath?.remoteEndpoint)
                conn.cancel()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.activeResolutions.removeValue(forKey: id)
                    guard let (host, port) = resolved else { return }
                    let formattedHost = host.contains(":") ? "[\(host)]" : host
                    let url = "http://\(formattedHost):\(port)"
                    let relay = DiscoveredRelay(id: id, name: name, host: host, port: port, url: url)
                    if let idx = self.discoveredRelays.firstIndex(where: { $0.id == id }) {
                        self.discoveredRelays[idx] = relay
                    } else {
                        self.discoveredRelays.append(relay)
                        self.discoveredRelays.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                    }
                }
            case .failed, .cancelled:
                Task { @MainActor [weak self] in
                    self?.activeResolutions.removeValue(forKey: id)
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private nonisolated static func extractHostPort(from endpoint: NWEndpoint?) -> (String, Int)? {
        guard case let .hostPort(host, port) = endpoint else { return nil }
        let rawHost: String
        switch host {
        case .ipv4(let addr):
            rawHost = "\(addr)"
        case .ipv6(let addr):
            let s = "\(addr)"
            rawHost = s.split(separator: "%").first.map(String.init) ?? s
        case .name(let hostname, _):
            rawHost = hostname
        @unknown default:
            return nil
        }
        let cleaned = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return (cleaned, Int(port.rawValue))
    }
}

// MARK: - Local Offline Disk Cache (~/Library/Caches/WeChatDesktop/offline-cache.json)

struct OfflineProfileSnapshot: Codable {
    var updatedAt: Date
    var chats: [ChatSession]
    var messagesByChat: [String: [ChatMessage]]
}

struct OfflineDiskCacheStore: Codable {
    var profiles: [String: OfflineProfileSnapshot] = [:]
}

final class OfflineDiskCache {
    static let shared = OfflineDiskCache()
    private let ioQueue = DispatchQueue(label: "com.hongkongkiwi.wechat-relay.offline-cache", qos: .utility)

    private var cacheFileURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        return base
            .appendingPathComponent("WeChatDesktop", isDirectory: true)
            .appendingPathComponent("offline-cache.json")
    }

    private func normalizedKey(for profileURL: String) -> String {
        profileURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
    }

    func loadSnapshot(for profileURL: String) -> OfflineProfileSnapshot? {
        let key = normalizedKey(for: profileURL)
        guard !key.isEmpty,
              let data = try? Data(contentsOf: cacheFileURL),
              let store = try? JSONDecoder().decode(OfflineDiskCacheStore.self, from: data) else {
            return nil
        }
        return store.profiles[key]
    }

    func saveSnapshot(profileURL: String, chats: [ChatSession], messagesByChat: [String: [ChatMessage]]) {
        let key = normalizedKey(for: profileURL)
        guard !key.isEmpty else { return }

        // Cap stored messages per chat to keep the offline cache fast and compact
        var trimmedMessages: [String: [ChatMessage]] = [:]
        for (chatName, msgs) in messagesByChat.prefix(50) where !msgs.isEmpty {
            trimmedMessages[chatName] = Array(msgs.suffix(60))
        }
        let snapshot = OfflineProfileSnapshot(
            updatedAt: Date(),
            chats: chats,
            messagesByChat: trimmedMessages
        )
        let url = cacheFileURL

        ioQueue.async {
            var store = (try? Data(contentsOf: url)).flatMap {
                try? JSONDecoder().decode(OfflineDiskCacheStore.self, from: $0)
            } ?? OfflineDiskCacheStore()
            store.profiles[key] = snapshot
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let encoded = try? JSONEncoder().encode(store) {
                try? encoded.write(to: url, options: .atomic)
            }
        }
    }
}

// MARK: - Touch ID / Biometric Lock Manager

@MainActor
final class BiometricLockManager: ObservableObject {
    static let shared = BiometricLockManager()
    private static let prefKey = "wechat_desktop_require_biometric_lock"

    @Published var requireLockOnLaunch: Bool {
        didSet {
            UserDefaults.standard.set(requireLockOnLaunch, forKey: Self.prefKey)
            if !requireLockOnLaunch {
                isLocked = false
                authError = nil
            }
        }
    }
    @Published var isLocked: Bool
    @Published var isAuthenticating = false
    @Published var authError: String? = nil

    private init() {
        let enabled = UserDefaults.standard.bool(forKey: Self.prefKey)
        self.requireLockOnLaunch = enabled
        self.isLocked = enabled
    }

    func lockNow() {
        authError = nil
        isLocked = true
    }

    func authenticate() {
        guard isLocked, !isAuthenticating else { return }
        isAuthenticating = true
        authError = nil

        let context = LAContext()
        var policyError: NSError?
        let policy: LAPolicy = .deviceOwnerAuthentication

        guard context.canEvaluatePolicy(policy, error: &policyError) else {
            isAuthenticating = false
            authError = policyError?.localizedDescription ?? "Biometric or password authentication is unavailable on this Mac."
            return
        }

        context.evaluatePolicy(policy, localizedReason: "Unlock WeChat Relay") { [weak self] success, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAuthenticating = false
                if success {
                    self.isLocked = false
                    self.authError = nil
                } else {
                    self.authError = error?.localizedDescription ?? "Authentication cancelled."
                }
            }
        }
    }
}
