import Foundation
import SwiftUI
import Combine
import Network
import CryptoKit
import AVFoundation

// MARK: - TLS SHA-256 Leaf Certificate Pinning Delegate

public final class MobileRelayTLSDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private enum PinState: Equatable {
        case unpinned
        case pinned(String)
        case invalid
    }

    private let lock = NSLock()
    private var pinState: PinState

    public init(pinnedFingerprint: String?) {
        self.pinState = Self.parse(pinnedFingerprint)
    }

    public func updatePinnedFingerprint(_ fp: String?) {
        lock.lock()
        self.pinState = Self.parse(fp)
        lock.unlock()
    }

    public static func isValidFingerprint(_ raw: String) -> Bool {
        switch parse(raw) {
        case .unpinned, .pinned:
            return true
        case .invalid:
            return false
        }
    }

    private static func parse(_ raw: String?) -> PinState {
        guard let raw else { return .unpinned }
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.isEmpty { return .unpinned }
        if cleaned.hasPrefix("sha256:") {
            cleaned = String(cleaned.dropFirst("sha256:".count))
        }
        let hex = cleaned
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
        guard hex.count == 64,
              hex.unicodeScalars.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) else {
            return .invalid
        }
        return .pinned(hex)
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        lock.lock()
        let state = pinState
        lock.unlock()

        switch state {
        case .unpinned:
            completionHandler(.performDefaultHandling, nil)
            return
        case .invalid:
            // Fail closed when the user configured a malformed fingerprint pin.
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        case .pinned(let expected):
            guard let certs = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let leaf = certs.first else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let der = SecCertificateCopyData(leaf) as Data
            let digest = SHA256.hash(data: der)
            let actual = digest.map { String(format: "%02x", $0) }.joined()
            if actual == expected {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }
}

// MARK: - Single Remote Relay Client (Protocol v2 + HTTPS/WSS + TLS Pinning)

@MainActor
public final class MobileRelayClient: ObservableObject, Identifiable {
    public let id: UUID
    @Published public var account: RelayAccount

    @Published public var isConnected: Bool = false
    @Published public var statusMessage: String = "Connecting..."
    @Published public var hostName: String = ""
    @Published public var instances: [MobileWeChatInstance] = []
    @Published public var selectedPid: Int32? = nil
    @Published public var chats: [MobileChatSession] = []
    @Published public var activeChat: String? = nil
    @Published public var messages: [MobileChatMessage] = []
    @Published public var pendingMessages: [MobilePendingMessage] = []
    @Published public var quotedMessage: MobileChatMessage? = nil
    @Published public var contacts: [MobileContactEntry] = []
    @Published public var friendRequests: [MobileFriendRequest] = []
    @Published public var moments: [MobileMomentItem] = []
    @Published public var favorites: [MobileFavoriteItem] = []
    @Published public var searchHits: [MobileSearchHit] = []
    @Published public var cacheStats: MobileCacheStats? = nil
    @Published public var chatInfo: MobileChatInfo? = nil
    @Published public var chatInfoLines: [String] = []
    @Published public var isLoadingMessages: Bool = false
    @Published public var isSending: Bool = false
    @Published public var lastError: String? = nil
    @Published public var lastEventSeq: UInt64 = 0
    @Published public var latencyMs: Int? = nil
    @Published public var protocolVersion: Int = 1
    @Published public var loginQRImage: PlatformImage? = nil
    @Published public var loginState: String? = nil
    @Published public var drafts: [String: String] = [:]
    @Published public var cachedAvatars: [String: PlatformImage] = [:]
    @Published public var cachedMediaImages: [String: PlatformImage] = [:]
    @Published public var cachedMediaURLs: [String: URL] = [:]
    @Published public var loadingMediaIds: Set<String> = []

    public var totalUnread: UInt32 {
        chats.reduce(0) { acc, c in
            if let cnt = c.unread_count, cnt > 0 { return acc + cnt }
            return acc + (c.unread ? 1 : 0)
        }
    }

    private var wsTask: URLSessionWebSocketTask?
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var pendingCallbacks: [String: CheckedContinuation<[String: Any], Never>] = [:]
    private var isManuallyDisconnected = false
    private var reconnectDelaySeconds: UInt64 = 1
    private var reconnectGeneration: UInt64 = 0
    private var messagesLoadToken = UUID()
    private var heartbeatIntervalSeconds: TimeInterval = 25
    private var lastServerActivityAt: Date = Date()
    private var lastPingSentAt: Date? = nil
    private var messageOffset: Int = 0
    private var offlineCache = MobileOfflineCachePayload()
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.hongkongkiwi.wechatmobile.net")
    private var lastPathSig: String? = nil
    private let tlsDelegate: MobileRelayTLSDelegate
    private let session: URLSession

    public init(account: RelayAccount) {
        self.id = account.id
        self.account = account
        self.selectedPid = account.preferredPid
        let delegate = MobileRelayTLSDelegate(pinnedFingerprint: account.tlsPinnedFingerprint)
        self.tlsDelegate = delegate
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 120
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

        if let saved = UserDefaults.standard.dictionary(forKey: "mobile_drafts_\(account.id.uuidString)") as? [String: String] {
            self.drafts = saved
        }
        // Instant offline startup from disk cache
        if let disk = MobileOfflineCacheStore.load(accountId: account.id) {
            self.offlineCache = disk
            self.chats = disk.chats
        }
        MobileNotificationHelper.shared.requestPermissionIfNeeded()
        startPathMonitor()
    }

    deinit {
        pathMonitor.cancel()
        heartbeatTask?.cancel()
        reconnectTask?.cancel()
        wsTask?.cancel(with: .goingAway, reason: nil)
    }

    public func shutdown() {
        disconnect(manual: true)
        pathMonitor.cancel()
        session.invalidateAndCancel()
    }

    public func updateAccount(_ updated: RelayAccount) {
        account = updated
        selectedPid = updated.preferredPid
        tlsDelegate.updatePinnedFingerprint(updated.tlsPinnedFingerprint)
        connect(resetSeq: true)
    }

    public func draft(for chatName: String) -> String {
        drafts[chatName] ?? ""
    }

    public func setDraft(_ text: String, for chatName: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if drafts.removeValue(forKey: chatName) != nil {
                UserDefaults.standard.set(drafts, forKey: "mobile_drafts_\(account.id.uuidString)")
            }
        } else if drafts[chatName] != text {
            drafts[chatName] = text
            UserDefaults.standard.set(drafts, forKey: "mobile_drafts_\(account.id.uuidString)")
        }
    }

    private func persistOfflineChats() {
        offlineCache.chats = chats
        offlineCache.updatedAt = Date()
        MobileOfflineCacheStore.save(offlineCache, accountId: account.id)
    }

    private func persistOfflineMessages(_ msgs: [MobileChatMessage], for chatName: String) {
        // Keep up to 120 recent messages per chat on disk
        offlineCache.messagesByChat[chatName] = Array(msgs.suffix(120))
        offlineCache.updatedAt = Date()
        MobileOfflineCacheStore.save(offlineCache, accountId: account.id)
    }

    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let sig = path.availableInterfaces.map { "\($0.name):\($0.type)" }.sorted().joined(separator: ",")
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prev = self.lastPathSig
                self.lastPathSig = sig
                if path.status == .satisfied && !self.isManuallyDisconnected {
                    // Ignore the initial path update if a connection attempt is already active.
                    if prev == nil && self.wsTask != nil { return }
                    if !self.isConnected || (prev != nil && prev != sig) {
                        self.reconnectDelaySeconds = 1
                        self.connect()
                    }
                } else if path.status != .satisfied {
                    self.statusMessage = "Offline — waiting for network..."
                }
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    private func normalizedBaseURL() -> String {
        var raw = account.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        if !raw.contains("://") { raw = "https://" + raw }
        return raw
    }

    private func buildURL(path: String, queryItems: [URLQueryItem] = [], webSocket: Bool = false) -> URL? {
        guard var comps = URLComponents(string: normalizedBaseURL()) else { return nil }
        if webSocket {
            comps.scheme = (comps.scheme == "https" || comps.scheme == "wss") ? "wss" : "ws"
        } else if comps.scheme == "wss" {
            comps.scheme = "https"
        } else if comps.scheme == "ws" {
            comps.scheme = "http"
        }
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + path
        // Auth tokens are sent exclusively via Authorization / X-Relay-Token headers, never in URL query strings.
        if !queryItems.isEmpty { comps.queryItems = queryItems }
        return comps.url
    }

    private func applyAuthHeaders(to req: inout URLRequest) {
        if !account.token.isEmpty {
            req.setValue("Bearer \(account.token)", forHTTPHeaderField: "Authorization")
            req.setValue(account.token, forHTTPHeaderField: "X-Relay-Token")
        }
    }

    public func connect(resetSeq: Bool = false) {
        disconnect(manual: false)
        isManuallyDisconnected = false
        if resetSeq { lastEventSeq = 0 }

        var q: [URLQueryItem] = []
        if let pid = selectedPid { q.append(URLQueryItem(name: "pid", value: String(pid))) }
        if let active = activeChat, !active.isEmpty { q.append(URLQueryItem(name: "active_chat", value: active)) }
        if lastEventSeq > 0 { q.append(URLQueryItem(name: "last_seq", value: String(lastEventSeq))) }

        guard let url = buildURL(path: "/ws", queryItems: q, webSocket: true) else {
            statusMessage = "Invalid relay URL"
            return
        }

        statusMessage = "Connecting to \(account.name)..."
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        applyAuthHeaders(to: &req)
        let task = session.webSocketTask(with: req)
        self.wsTask = task
        task.resume()
        lastServerActivityAt = Date()
        startHeartbeat()

        Task { [weak self] in
            await self?.receiveLoop(task: task)
        }
    }

    public func disconnect(manual: Bool = true) {
        isManuallyDisconnected = manual
        reconnectGeneration &+= 1
        reconnectTask?.cancel()
        reconnectTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        isConnected = false
        let pending = pendingCallbacks
        pendingCallbacks.removeAll()
        for (_, cont) in pending {
            cont.resume(returning: ["ok": false, "error": "Disconnected"])
        }
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval = max(10, min(self?.heartbeatIntervalSeconds ?? 25, 45))
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard let self, !Task.isCancelled, let ws = self.wsTask else { break }
                let staleThreshold = max(35, interval * 2.5)
                if Date().timeIntervalSince(self.lastServerActivityAt) > staleThreshold {
                    self.handleDisconnect(task: ws, reason: "Connection stalled — reconnecting...")
                    break
                }
                self.lastPingSentAt = Date()
                try? await ws.send(.string(#"{"kind":"ping"}"#))
            }
        }
    }

    public func sendSubscribe(pid: Int32?, activeChat chat: String? = nil) {
        guard let ws = wsTask, isConnected else { return }
        var payload: [String: Any] = ["kind": "subscribe"]
        if let pid { payload["pid"] = pid }
        if let effectiveChat = chat ?? activeChat, !effectiveChat.isEmpty {
            payload["active_chat"] = effectiveChat
        }
        if lastEventSeq > 0 {
            payload["last_seq"] = lastEventSeq
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            Task { try? await ws.send(.string(text)) }
        }
    }

    public func syncNow(forceRefresh: Bool = false) async {
        if let ws = wsTask, isConnected {
            var payload: [String: Any] = [
                "kind": "sync",
                "force_refresh": forceRefresh
            ]
            if let pid = selectedPid { payload["pid"] = pid }
            if let activeChat, !activeChat.isEmpty { payload["active_chat"] = activeChat }
            if lastEventSeq > 0 && !forceRefresh { payload["since_seq"] = lastEventSeq }
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let text = String(data: data, encoding: .utf8) {
                try? await ws.send(.string(text))
                return
            }
        }

        // HTTP fallback: GET /api/v1/sync
        var items: [URLQueryItem] = []
        if let pid = selectedPid { items.append(URLQueryItem(name: "pid", value: String(pid))) }
        if let activeChat, !activeChat.isEmpty { items.append(URLQueryItem(name: "active_chat", value: activeChat)) }
        if lastEventSeq > 0 && !forceRefresh { items.append(URLQueryItem(name: "since_seq", value: String(lastEventSeq))) }
        if forceRefresh { items.append(URLQueryItem(name: "force_refresh", value: "true")) }
        guard let url = buildURL(path: "/api/v1/sync", queryItems: items) else { return }
        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let mode = obj["mode"] as? String {
            if mode == "replay", let events = obj["events"] as? [[String: Any]] {
                for ev in events {
                    handleRelayEvent(ev)
                }
            } else if mode == "snapshot", let snap = obj["snapshot"] as? [String: Any] {
                handleRelayEvent(snap)
            }
        }
    }

    private func handleDisconnect(task: URLSessionWebSocketTask, reason: String) {
        guard self.wsTask === task else { return }
        heartbeatTask?.cancel()
        heartbeatTask = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        isConnected = false
        statusMessage = reason
        let pending = pendingCallbacks
        pendingCallbacks.removeAll()
        for (_, cont) in pending {
            cont.resume(returning: ["ok": false, "error": reason])
        }
        guard !isManuallyDisconnected else { return }
        let delay = reconnectDelaySeconds
        reconnectDelaySeconds = min(reconnectDelaySeconds * 2, 20)
        reconnectGeneration &+= 1
        let gen = reconnectGeneration
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard let self, !Task.isCancelled,
                  self.reconnectGeneration == gen,
                  !self.isManuallyDisconnected,
                  !self.isConnected else { return }
            self.connect()
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled && self.wsTask === task {
            do {
                let message = try await task.receive()
                lastServerActivityAt = Date()
                switch message {
                case .string(let text):
                    handleIncomingJSON(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        handleIncomingJSON(text)
                    }
                @unknown default:
                    break
                }
            } catch {
                if self.wsTask === task {
                    handleDisconnect(task: task, reason: "Disconnected — retrying...")
                }
                return
            }
        }
    }

    private func handleIncomingJSON(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = obj["kind"] as? String else { return }

        if let seqNum = obj["seq"] as? NSNumber, seqNum.uint64Value > lastEventSeq {
            lastEventSeq = seqNum.uint64Value
        }

        switch kind {
        case "pong":
            if let sent = lastPingSentAt {
                latencyMs = max(1, Int(Date().timeIntervalSince(sent) * 1000))
                lastPingSentAt = nil
            }
            if let latest = (obj["latest_seq"] as? NSNumber)?.uint64Value, latest > lastEventSeq {
                Task { await syncNow(forceRefresh: false) }
            }
        case "result":
            if let reqId = obj["request_id"] as? String,
               let resp = obj["response"] as? [String: Any],
               let cont = pendingCallbacks.removeValue(forKey: reqId) {
                cont.resume(returning: resp)
            }
        case "error":
            if let msg = obj["message"] as? String {
                lastError = msg
            }
        case "event":
            // Wire format is FLAT: {"kind":"event","seq":...,"type":"connected"|...}
            handleRelayEvent(obj)
        default:
            break
        }
    }

    private func handleRelayEvent(_ ev: [String: Any]) {
        if let seqNum = ev["seq"] as? NSNumber, seqNum.uint64Value > lastEventSeq {
            lastEventSeq = seqNum.uint64Value
        }
        guard let type = ev["type"] as? String else { return }

        switch type {
        case "connected":
            isConnected = true
            reconnectDelaySeconds = 1
            hostName = (ev["host_name"] as? String) ?? account.name
            protocolVersion = (ev["protocol_version"] as? Int) ?? 1
            if let hbMs = ev["heartbeat_interval_ms"] as? Double, hbMs >= 5000 {
                heartbeatIntervalSeconds = hbMs / 1000.0
            }
            let hadPriorSeq = lastEventSeq > 0
            let serverLatestSeq = (ev["latest_seq"] as? NSNumber)?.uint64Value ?? 0
            if serverLatestSeq < lastEventSeq {
                // Relay restarted — reset cursor so we accept a fresh snapshot
                lastEventSeq = serverLatestSeq
            }
            if let instRaw = ev["instances"],
               let d = try? JSONSerialization.data(withJSONObject: instRaw),
               let parsed = try? JSONDecoder().decode([MobileWeChatInstance].self, from: d) {
                instances = parsed
                if let current = selectedPid, !parsed.contains(where: { $0.pid == current }) {
                    selectedPid = parsed.first?.pid
                } else if selectedPid == nil {
                    selectedPid = parsed.first?.pid
                }
            }
            sendSubscribe(pid: selectedPid, activeChat: activeChat)
            statusMessage = "Connected · \(hostName) (\(instances.count) instance\(instances.count == 1 ? "" : "s"))"
            Task {
                if hadPriorSeq {
                    await syncNow(forceRefresh: false)
                }
                await loadCachedChats()
                await loadCacheStats()
                await refreshChats()
            }

        case "subscribed":
            if let latest = (ev["latest_seq"] as? NSNumber)?.uint64Value, latest > lastEventSeq {
                lastEventSeq = latest
            }

        case "heartbeat":
            if let latest = (ev["latest_seq"] as? NSNumber)?.uint64Value, latest > lastEventSeq {
                Task { await syncNow(forceRefresh: false) }
            }

        case "sync_snapshot":
            let evPid = (ev["pid"] as? Int).map { Int32($0) }
            if let instRaw = ev["instances"],
               let d = try? JSONSerialization.data(withJSONObject: instRaw),
               let parsed = try? JSONDecoder().decode([MobileWeChatInstance].self, from: d),
               !parsed.isEmpty {
                instances = parsed
                if let current = selectedPid, !parsed.contains(where: { $0.pid == current }) {
                    selectedPid = parsed.first?.pid
                } else if selectedPid == nil {
                    selectedPid = parsed.first?.pid
                }
            }
            let targetPid = selectedPid
            if let targetPid, let evPid, evPid != targetPid { return }
            if let chatsRaw = ev["chats"],
               let d = try? JSONSerialization.data(withJSONObject: chatsRaw),
               let parsed = try? JSONDecoder().decode([MobileChatSession].self, from: d),
               !parsed.isEmpty {
                chats = parsed
                persistOfflineChats()
            }
            if let snapChat = ev["active_chat"] as? String, snapChat == activeChat,
               let msgsRaw = ev["messages"],
               let d = try? JSONSerialization.data(withJSONObject: msgsRaw),
               let parsed = try? JSONDecoder().decode([MobileChatMessage].self, from: d),
               !parsed.isEmpty {
                messages = parsed
                persistOfflineMessages(parsed, for: snapChat)
            }
            statusMessage = "Connected · \(hostName)"

        case "status_changed":
            if let instRaw = ev["instances"],
               let d = try? JSONSerialization.data(withJSONObject: instRaw),
               let parsed = try? JSONDecoder().decode([MobileWeChatInstance].self, from: d) {
                instances = parsed
                if let current = selectedPid, !parsed.contains(where: { $0.pid == current }) {
                    selectedPid = parsed.first?.pid
                } else if selectedPid == nil {
                    selectedPid = parsed.first?.pid
                }
            }
            statusMessage = "Connected · \(hostName) (\(instances.count) instance\(instances.count == 1 ? "" : "s"))"

        case "unread_update":
            let evPid = (ev["pid"] as? Int).map { Int32($0) }
            if let targetPid = selectedPid, let evPid, evPid != targetPid { return }
            if let chatsRaw = ev["chats"],
               let d = try? JSONSerialization.data(withJSONObject: chatsRaw),
               let parsed = try? JSONDecoder().decode([MobileChatSession].self, from: d),
               !parsed.isEmpty {
                chats = parsed
                persistOfflineChats()
            } else {
                Task { await refreshChats() }
            }
            if let deltasRaw = ev["deltas"],
               let d = try? JSONSerialization.data(withJSONObject: deltasRaw),
               let deltas = try? JSONDecoder().decode([MobileUnreadDelta].self, from: d) {
                for delta in deltas {
                    if MobileNotificationHelper.shared.isAppBackgrounded || delta.name != activeChat {
                        let title = delta.mentioned_me ? "[@You] \(delta.name)" : delta.name
                        let body = delta.preview ?? "New WeChat message (\(delta.current_unread) unread)"
                        MobileNotificationHelper.shared.postIncomingMessageNotification(
                            title: title,
                            body: body,
                            chatName: delta.name
                        )
                    }
                    if delta.name == activeChat {
                        Task { await loadMessages(chatName: delta.name, reset: true) }
                    }
                }
            }

        case "new_messages":
            let evPid = (ev["pid"] as? Int).map { Int32($0) }
            if let targetPid = selectedPid, let evPid, evPid != targetPid { return }
            guard let cn = ev["chat_name"] as? String else { return }
            var decodedMsgs: [MobileChatMessage] = []
            if let msgsRaw = ev["messages"],
               let d = try? JSONSerialization.data(withJSONObject: msgsRaw),
               let incoming = try? JSONDecoder().decode([MobileChatMessage].self, from: d) {
                decodedMsgs = incoming
                if cn == activeChat {
                    let existingIds = Set(messages.map(\.id))
                    let fresh = incoming.filter { !existingIds.contains($0.id) }
                    if !fresh.isEmpty {
                        messages.append(contentsOf: fresh)
                        persistOfflineMessages(messages, for: cn)
                    }
                } else {
                    var cached = offlineCache.messagesByChat[cn] ?? []
                    let existingIds = Set(cached.map(\.id))
                    let fresh = incoming.filter { !existingIds.contains($0.id) }
                    if !fresh.isEmpty {
                        cached.append(contentsOf: fresh)
                        persistOfflineMessages(cached, for: cn)
                    }
                }
            }
            if MobileNotificationHelper.shared.isAppBackgrounded || cn != activeChat {
                if let latest = decodedMsgs.last(where: { !$0.isSelf }) {
                    let senderPrefix = latest.sender_name.map { "\($0): " } ?? ""
                    MobileNotificationHelper.shared.postIncomingMessageNotification(
                        title: cn,
                        body: "\(senderPrefix)\(latest.text)",
                        chatName: cn
                    )
                }
            }
            Task { await refreshChats() }

        case "message_sent":
            let evPid = (ev["pid"] as? Int).map { Int32($0) }
            if let targetPid = selectedPid, let evPid, evPid != targetPid { return }
            if let cn = ev["chat_name"] as? String, cn == activeChat {
                Task { await loadMessages(chatName: cn, reset: true) }
            }

        default:
            break
        }
    }

    // MARK: - RPC Invocation (WS WsClientMessage::Invoke + Flat HTTP InvokeRequest)

    public func invoke(tool: String, args: [String: Any] = [:], idempotencyKey: String? = nil) async -> [String: Any] {
        var payloadArgs = args
        if let pid = selectedPid, payloadArgs["pid"] == nil {
            payloadArgs["pid"] = pid
        }
        let effectiveIdempKey = idempotencyKey ?? UUID().uuidString

        // 1. WebSocket fast path: WsClientMessage::Invoke
        // {"kind":"invoke","request_id":...,"idempotency_key":...,"command":{"tool":tool,"args":payloadArgs}}
        if isConnected, let ws = wsTask {
            let reqId = UUID().uuidString
            let frame: [String: Any] = [
                "kind": "invoke",
                "request_id": reqId,
                "idempotency_key": effectiveIdempKey,
                "command": [
                    "tool": tool,
                    "args": payloadArgs
                ]
            ]

            if let data = try? JSONSerialization.data(withJSONObject: frame),
               let jsonStr = String(data: data, encoding: .utf8) {
                let res: [String: Any] = await withCheckedContinuation { cont in
                    pendingCallbacks[reqId] = cont
                    Task {
                        do {
                            try await ws.send(.string(jsonStr))
                        } catch {
                            if let c = self.pendingCallbacks.removeValue(forKey: reqId) {
                                c.resume(returning: ["ok": false, "error": error.localizedDescription, "_ws_retryable": true])
                            }
                        }
                    }
                    Task {
                        try? await Task.sleep(nanoseconds: 25_000_000_000)
                        if let c = self.pendingCallbacks.removeValue(forKey: reqId) {
                            c.resume(returning: ["ok": false, "error": "RPC request '\(tool)' timed out", "_ws_retryable": true])
                        }
                    }
                }
                let retryable = (res["_ws_retryable"] as? Bool) == true || (res["error"] as? String) == "Disconnected"
                if !retryable {
                    return res
                }
            }
        }

        // 2. HTTP Fallback: InvokeRequest (FLAT — NO "command" wrapper!)
        // {"tool":tool,"args":payloadArgs,"idempotency_key":...,"request_id":...}
        guard let url = buildURL(path: "/api/v1/invoke") else {
            return ["ok": false, "error": "Invalid relay URL"]
        }
        let body: [String: Any] = [
            "request_id": effectiveIdempKey,
            "idempotency_key": effectiveIdempKey,
            "tool": tool,
            "args": payloadArgs
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            return ["ok": false, "error": "Failed to encode RPC request"]
        }

        var lastErr = "Empty response"
        for attempt in 0..<3 {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 35
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(effectiveIdempKey, forHTTPHeaderField: "Idempotency-Key")
            applyAuthHeaders(to: &req)
            req.httpBody = bodyData

            do {
                let (data, resp) = try await session.data(for: req)
                if let http = resp as? HTTPURLResponse {
                    let retryable = http.statusCode == 429
                        || (502...504).contains(http.statusCode)
                        || (520...526).contains(http.statusCode)
                    if retryable && attempt < 2 {
                        lastErr = "HTTP \(http.statusCode)"
                        try? await Task.sleep(nanoseconds: UInt64(400_000_000 * (1 << attempt)))
                        continue
                    }
                }
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    return json
                }
                lastErr = "Invalid JSON response"
            } catch {
                lastErr = error.localizedDescription
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: UInt64(400_000_000 * (1 << attempt)))
                    continue
                }
            }
        }
        return ["ok": false, "error": lastErr]
    }

    // MARK: - SQLite Cache Endpoints (/api/v1/cache/*)

    private func cacheRequest(path: String, queryItems: [URLQueryItem] = []) async -> [String: Any]? {
        guard let url = buildURL(path: path, queryItems: queryItems) else { return nil }
        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    public func loadCacheStats() async {
        guard let obj = await cacheRequest(path: "/api/v1/cache/stats"),
              let d = try? JSONSerialization.data(withJSONObject: obj),
              let stats = try? JSONDecoder().decode(MobileCacheStats.self, from: d) else { return }
        cacheStats = stats
    }

    public func loadCachedChats() async {
        let items = selectedPid.map { [URLQueryItem(name: "pid", value: String($0))] } ?? []
        guard let obj = await cacheRequest(path: "/api/v1/cache/chats", queryItems: items),
              let raw = obj["chats"],
              let d = try? JSONSerialization.data(withJSONObject: raw),
              let parsed = try? JSONDecoder().decode([MobileChatSession].self, from: d),
              !parsed.isEmpty else { return }
        if chats.isEmpty {
            chats = parsed
            persistOfflineChats()
        }
    }

    public func loadCachedMessages(chatName: String) async {
        var items = [
            URLQueryItem(name: "chat_name", value: chatName),
            URLQueryItem(name: "limit", value: "60")
        ]
        if let pid = selectedPid {
            items.append(URLQueryItem(name: "pid", value: String(pid)))
        }
        guard let obj = await cacheRequest(path: "/api/v1/cache/messages", queryItems: items),
              let raw = obj["messages"],
              let d = try? JSONSerialization.data(withJSONObject: raw),
              let parsed = try? JSONDecoder().decode([MobileChatMessage].self, from: d),
              !parsed.isEmpty else { return }
        if activeChat == chatName {
            messages = parsed
            persistOfflineMessages(parsed, for: chatName)
        }
    }

    // MARK: - Media Upload / Download / Inline Caching

    public func uploadMedia(data: Data, filename: String) async -> String? {
        guard let url = buildURL(path: "/api/v1/media/upload", queryItems: [
            URLQueryItem(name: "filename", value: filename)
        ]) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &req)
        req.httpBody = data
        do {
            let (respData, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                lastError = "Upload failed (HTTP \(http.statusCode))"
                return nil
            }
            if let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
               let path = json["path"] as? String {
                return path
            }
        } catch {
            lastError = error.localizedDescription
        }
        return nil
    }

    public func downloadRemoteMedia(hostPath: String) async -> Data? {
        guard let url = buildURL(path: "/api/v1/media/file", queryItems: [
            URLQueryItem(name: "path", value: hostPath)
        ]) else { return nil }
        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        return data
    }

    public func fetchAndCacheMedia(for msg: MobileChatMessage, chatName: String) async -> URL? {
        if let existing = cachedMediaURLs[msg.id], FileManager.default.fileExists(atPath: existing.path) {
            return existing
        }
        loadingMediaIds.insert(msg.id)
        defer { loadingMediaIds.remove(msg.id) }

        let mediaType: String = msg.isVoiceMessage
            ? "voice"
            : (msg.isStickerMessage ? "sticker_preview" : (msg.isImageMessage ? "image_preview" : (msg.isVideoMessage ? "video" : "file")))
        let res = await invoke(tool: "download_chat_media", args: [
            "chat_name": chatName,
            "query": String(msg.text.prefix(32)),
            "media_type": mediaType
        ])
        guard let hostPath = res["path"] as? String,
              let data = await downloadRemoteMedia(hostPath: hostPath) else {
            if let err = res["error"] as? String { lastError = err }
            return nil
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("WeChatMobileMedia", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = URL(fileURLWithPath: hostPath).pathExtension
        let safeExt = ext.isEmpty ? (msg.isVoiceMessage ? "m4a" : "png") : ext
        let digest = SHA256.hash(data: Data(msg.id.utf8))
        let safeHash = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        let dest = dir.appendingPathComponent("\(safeHash).\(safeExt)")
        do {
            try data.write(to: dest)
            cachedMediaURLs[msg.id] = dest
            if let img = PlatformImage(data: data) {
                cachedMediaImages[msg.id] = img
            }
            return dest
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    // MARK: - High-Level Actions

    public func refreshChats(unreadOnly: Bool = false) async {
        let res = await invoke(tool: "list_recent_chats", args: ["limit": 50, "unread_only": unreadOnly])
        if let raw = res["chats"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let decoded = try? JSONDecoder().decode([MobileChatSession].self, from: d) {
            chats = decoded
            persistOfflineChats()
        }
    }

    public func selectChat(_ name: String) async {
        activeChat = name
        quotedMessage = nil
        messageOffset = 0
        chatInfo = nil
        chatInfoLines = []
        // Instant local disk cache hydration
        if let offlineMsgs = offlineCache.messagesByChat[name], !offlineMsgs.isEmpty {
            messages = offlineMsgs
        } else {
            messages = []
        }
        sendSubscribe(pid: selectedPid, activeChat: name)
        await loadCachedMessages(chatName: name)
        await loadMessages(chatName: name, reset: true)
    }

    public func selectInstance(pid: Int32) async {
        guard selectedPid != pid else { return }
        selectedPid = pid
        activeChat = nil
        messages = []
        quotedMessage = nil
        chatInfo = nil
        chatInfoLines = []
        messageOffset = 0
        lastEventSeq = 0
        sendSubscribe(pid: pid, activeChat: nil)
        await loadCachedChats()
        await refreshChats()
    }

    public func loadMessages(chatName: String, reset: Bool = false) async {
        let targetPid = selectedPid
        let loadToken = UUID()
        messagesLoadToken = loadToken
        isLoadingMessages = true
        defer {
            if messagesLoadToken == loadToken {
                isLoadingMessages = false
            }
        }
        if reset { messageOffset = 0 }
        let res = await invoke(tool: "fetch_messages_by_chat", args: [
            "chat_name": chatName,
            "limit": 40,
            "offset": messageOffset
        ])
        guard activeChat == chatName, selectedPid == targetPid else { return }
        if let raw = res["messages"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let decoded = try? JSONDecoder().decode([MobileChatMessage].self, from: d) {
            if reset {
                messages = decoded
            } else {
                let existing = Set(messages.map(\.id))
                let older = decoded.filter { !existing.contains($0.id) }
                messages.insert(contentsOf: older, at: 0)
            }
            messageOffset += decoded.count
            persistOfflineMessages(messages, for: chatName)
        }
    }

    public func sendMessage(
        text: String,
        filePaths: [String] = [],
        mentionUsers: [String] = [],
        mentionAll: Bool = false
    ) async {
        guard let chatName = activeChat else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty || !filePaths.isEmpty else { return }

        let idempKey = UUID().uuidString
        let quote = quotedMessage
        quotedMessage = nil
        let pending = MobilePendingMessage(
            id: idempKey,
            chatName: chatName,
            text: clean.isEmpty ? "[Attachment]" : clean,
            filePaths: filePaths,
            mentionUsers: mentionUsers,
            mentionAll: mentionAll,
            quotedText: quote?.text,
            quoteSender: quote?.sender_name,
            createdAt: Date(),
            state: .sending
        )
        pendingMessages.append(pending)
        await deliverPendingMessage(pending)
    }

    public func retryPendingMessage(_ item: MobilePendingMessage) async {
        guard let idx = pendingMessages.firstIndex(where: { $0.id == item.id }) else { return }
        pendingMessages[idx].state = .sending
        await deliverPendingMessage(pendingMessages[idx])
    }

    public func dismissPendingMessage(_ item: MobilePendingMessage) {
        pendingMessages.removeAll { $0.id == item.id }
    }

    private func deliverPendingMessage(_ item: MobilePendingMessage) async {
        isSending = true
        defer { isSending = false }

        var args: [String: Any] = ["chat_name": item.chatName]
        if item.text != "[Attachment]" || item.filePaths.isEmpty {
            args["messages"] = [item.text]
        } else {
            args["messages"] = []
        }
        if !item.filePaths.isEmpty { args["file_paths"] = item.filePaths }
        if !item.mentionUsers.isEmpty { args["mention_users"] = item.mentionUsers }
        if item.mentionAll { args["mention_all"] = true }
        if let q = item.quotedText {
            args["quote_message"] = String(q.prefix(40))
            if let sender = item.quoteSender { args["quote_sender"] = sender }
        }

        let res = await invoke(tool: "reply_to_messages_by_chat", args: args, idempotencyKey: item.id)
        if (res["ok"] as? Bool) == true {
            pendingMessages.removeAll { $0.id == item.id }
            setDraft("", for: item.chatName)
            if activeChat == item.chatName {
                await loadMessages(chatName: item.chatName, reset: true)
            }
        } else {
            let err = (res["error"] as? String) ?? "Send failed"
            if let idx = pendingMessages.firstIndex(where: { $0.id == item.id }) {
                pendingMessages[idx].state = .failed(err)
            }
            lastError = err
        }
    }

    public func forwardMessage(_ msg: MobileChatMessage, fromChat: String, toChats: [String]) async {
        let targets = toChats.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !targets.isEmpty else { return }
        let res = await invoke(tool: "forward_message_by_chat", args: [
            "from_chat_name": fromChat,
            "to_chat_name": targets,
            "query": String(msg.text.prefix(40)),
            "confirm_forward": true
        ])
        if res["ok"] as? Bool != true {
            lastError = res["error"] as? String ?? "Forward failed"
        }
    }

    public func createGroupChat(name: String, members: [String]) async -> Bool {
        let cleanMembers = members.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard cleanMembers.count >= 2 else {
            lastError = "At least 2 members are required to create a group."
            return false
        }
        var args: [String: Any] = [
            "members": cleanMembers,
            "confirm": true
        ]
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanName.isEmpty { args["group_name"] = cleanName }
        let res = await invoke(tool: "create_group_chat", args: args)
        if res["ok"] as? Bool == true {
            await refreshChats()
            return true
        }
        lastError = res["error"] as? String ?? "Failed to create group"
        return false
    }

    public func transcribeVoice(message: MobileChatMessage) async {
        guard let chat = activeChat else { return }
        let res = await invoke(tool: "transcribe_voice", args: [
            "chat_name": chat,
            "query": message.text
        ])
        if let raw = res["messages"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let parsed = try? JSONDecoder().decode([MobileChatMessage].self, from: d) {
            messages = parsed
            persistOfflineMessages(parsed, for: chat)
        } else if res["ok"] as? Bool != true {
            lastError = res["error"] as? String ?? "Voice transcription failed"
        }
    }

    public func favoriteMessage(_ msg: MobileChatMessage) async {
        guard let chat = activeChat else { return }
        let res = await invoke(tool: "favorite_message", args: [
            "chat_name": chat,
            "query": String(msg.text.prefix(40))
        ])
        if res["ok"] as? Bool != true {
            lastError = res["error"] as? String ?? "Failed to favorite message"
        }
    }

    public func recallMessage(_ msg: MobileChatMessage) async {
        guard let chat = activeChat else { return }
        let res = await invoke(tool: "recall_message", args: [
            "chat_name": chat,
            "query": String(msg.text.prefix(40)),
            "confirm": true
        ])
        if res["ok"] as? Bool == true {
            await loadMessages(chatName: chat, reset: true)
        } else {
            lastError = res["error"] as? String ?? "Recall failed"
        }
    }

    public func deleteMessage(_ msg: MobileChatMessage) async {
        guard let chat = activeChat else { return }
        let res = await invoke(tool: "delete_message", args: [
            "chat_name": chat,
            "query": String(msg.text.prefix(40)),
            "confirm": true
        ])
        if res["ok"] as? Bool == true {
            await loadMessages(chatName: chat, reset: true)
        } else {
            lastError = res["error"] as? String ?? "Delete failed"
        }
    }

    public func loadChatInfo(chatName: String) async {
        let res = await invoke(tool: "get_chat_info", args: ["chat_name": chatName])
        if let lines = res["raw_drawer_lines"] as? [String] {
            chatInfoLines = lines
        }
        if let infoObj = res["info"] ?? res["chat_info"],
           let d = try? JSONSerialization.data(withJSONObject: infoObj),
           let decoded = try? JSONDecoder().decode(MobileChatInfo.self, from: d) {
            chatInfo = decoded
        } else if let d = try? JSONSerialization.data(withJSONObject: res),
                  let decoded = try? JSONDecoder().decode(MobileChatInfo.self, from: d) {
            chatInfo = decoded
        }
    }

    public func editGroupChatInfo(
        chatName: String,
        groupRemark: String? = nil,
        myAliasInGroup: String? = nil
    ) async -> Bool {
        var args: [String: Any] = [
            "chat_name": chatName,
            "confirm": true
        ]
        if let r = groupRemark, !r.isEmpty { args["group_remark"] = r }
        if let a = myAliasInGroup, !a.isEmpty { args["my_alias_in_group"] = a }
        let res = await invoke(tool: "edit_group_chat_info", args: args)
        if res["ok"] as? Bool == true {
            await loadChatInfo(chatName: chatName)
            return true
        }
        lastError = res["error"] as? String ?? "Failed to update group info"
        return false
    }

    public func manageGroupChat(
        chatName: String,
        action: String,
        members: [String] = [],
        newName: String? = nil,
        notice: String? = nil
    ) async -> Bool {
        var args: [String: Any] = [
            "chat_name": chatName,
            "action": action,
            "confirm": true
        ]
        if !members.isEmpty { args["members"] = members }
        if let n = newName, !n.isEmpty { args["new_name"] = n }
        if let nt = notice, !nt.isEmpty { args["notice"] = nt }
        let res = await invoke(tool: "manage_group_chat", args: args)
        if res["ok"] as? Bool == true {
            await refreshChats()
            if action != "leave_group" {
                await loadChatInfo(chatName: newName ?? chatName)
            }
            return true
        }
        lastError = res["error"] as? String ?? "Group action '\(action)' failed"
        return false
    }

    public func loadContacts(query: String = "") async {
        var args: [String: Any] = ["limit": 100]
        if !query.isEmpty { args["query"] = query }
        let res = await invoke(tool: "list_contacts", args: args)
        if let raw = res["contacts"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let decoded = try? JSONDecoder().decode([MobileContactEntry].self, from: d) {
            contacts = decoded
        }
    }

    public func manageContact(chatName: String, action: String) async {
        let res = await invoke(tool: "manage_contact", args: [
            "chat_name": chatName,
            "action": action,
            "confirm": true
        ])
        if res["ok"] as? Bool == true {
            await loadContacts()
        } else {
            lastError = res["error"] as? String ?? "Contact action '\(action)' failed"
        }
    }

    public func loadFriendRequests() async {
        let res = await invoke(tool: "list_friend_requests", args: ["limit": 30])
        if let raw = res["requests"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let decoded = try? JSONDecoder().decode([MobileFriendRequest].self, from: d) {
            friendRequests = decoded
        }
    }

    public func handleFriendRequest(name: String, action: String) async {
        let res = await invoke(tool: "handle_friend_request", args: [
            "name": name,
            "action": action,
            "confirm": true
        ])
        if res["ok"] as? Bool == true {
            await loadFriendRequests()
            if action == "accept" {
                await loadContacts()
            }
        } else {
            lastError = res["error"] as? String ?? "Friend request action failed"
        }
    }

    public func loadMoments() async {
        let res = await invoke(tool: "read_moments", args: ["scope": "timeline", "limit": 20])
        if let raw = res["moments"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let decoded = try? JSONDecoder().decode([MobileMomentItem].self, from: d) {
            moments = decoded
        }
    }

    public func interactMoment(
        action: String,
        author: String,
        query: String,
        commentText: String? = nil
    ) async {
        var args: [String: Any] = [
            "action": action,
            "author": author,
            "query": query,
            "confirm": true
        ]
        if let commentText, !commentText.isEmpty {
            args["comment_text"] = commentText
        }
        let res = await invoke(tool: "interact_moment", args: args)
        if res["ok"] as? Bool == true {
            await loadMoments()
        } else {
            lastError = res["error"] as? String ?? "Moment interaction failed"
        }
    }

    public func loadFavorites(query: String = "") async {
        var args: [String: Any] = ["limit": 30]
        if !query.isEmpty { args["query"] = query }
        let res = await invoke(tool: "list_favorites", args: args)
        if let raw = res["favorites"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let decoded = try? JSONDecoder().decode([MobileFavoriteItem].self, from: d) {
            favorites = decoded
        }
    }

    public func searchMessages(query: String, live: Bool = false) async {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { searchHits = []; return }
        if !live {
            var items = [
                URLQueryItem(name: "q", value: clean),
                URLQueryItem(name: "limit", value: "50")
            ]
            if let pid = selectedPid {
                items.append(URLQueryItem(name: "pid", value: String(pid)))
            }
            if let obj = await cacheRequest(path: "/api/v1/cache/search", queryItems: items),
               let raw = obj["hits"],
               let d = try? JSONSerialization.data(withJSONObject: raw),
               let decoded = try? JSONDecoder().decode([MobileSearchHit].self, from: d) {
                searchHits = decoded
                return
            }
        }
        let res = await invoke(tool: "search_chat_messages", args: ["query": clean, "limit": 30])
        if let raw = res["hits"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let decoded = try? JSONDecoder().decode([MobileSearchHit].self, from: d) {
            searchHits = decoded
        }
    }

    public func fetchLoginQR() async {
        let res = await invoke(tool: "get_login_qr")
        if let state = res["login_state"] as? String { loginState = state }
        if let b64 = res["image_base64"] as? String,
           let data = Data(base64Encoded: b64),
           let img = PlatformImage(data: data) {
            loginQRImage = img
        } else if let err = res["error"] as? String {
            lastError = err
        }
    }

    public func testConnection() async -> (Bool, String) {
        guard let url = buildURL(path: "/health") else { return (false, "Invalid URL") }
        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)
        let start = Date()
        do {
            let (data, resp) = try await session.data(for: req)
            let ms = max(1, Int(Date().timeIntervalSince(start) * 1000))
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let host = (obj["host"] as? String) ?? (obj["host_name"] as? String) ?? "relay"
                let tls = (obj["tls_enabled"] as? Bool) == true ? "TLS 1.3" : "HTTP"
                return (true, "OK (\(ms)ms · \(host) · \(tls))")
            }
            return (false, "HTTP \(code)")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    public func loadAvatar(for name: String) async {
        if cachedAvatars[name] != nil { return }
        guard let url = buildURL(path: "/api/v1/avatars", queryItems: [
            URLQueryItem(name: "name", value: name)
        ]) else { return }
        var req = URLRequest(url: url)
        applyAuthHeaders(to: &req)
        if let (data, resp) = try? await session.data(for: req),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let img = PlatformImage(data: data) {
            cachedAvatars[name] = img
        }
    }
}

// MARK: - Multi-Account Relay Manager

@MainActor
public final class RelayAccountManager: ObservableObject {
    @Published public var accounts: [RelayAccount] = []
    @Published public var activeAccountId: UUID? = nil
    @Published public private(set) var clients: [UUID: MobileRelayClient] = [:]
    @Published public private(set) var totalUnreadAcrossAllAccounts: UInt32 = 0

    private let storageKey = "wechat_mobile_relay_accounts_v1"
    private var clientSubscriptions: [UUID: AnyCancellable] = [:]
    private lazy var fallbackClient = MobileRelayClient(
        account: RelayAccount(name: "Default", relayURL: "http://127.0.0.1:8765")
    )

    public init() {
        loadAccounts()
        if accounts.isEmpty {
            let defaultAcc = RelayAccount(
                name: "Home Mac Relay",
                serviceLabel: "WeChat / WhatsApp Relay",
                relayURL: "http://127.0.0.1:8765"
            )
            accounts = [defaultAcc]
            saveAccounts()
        }
        activeAccountId = accounts.first?.id
        for acc in accounts {
            registerClient(for: acc)
        }
        recomputeTotalUnread()
    }

    private func registerClient(for acc: RelayAccount) {
        let client = MobileRelayClient(account: acc)
        clients[acc.id] = client
        clientSubscriptions[acc.id] = client.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.recomputeTotalUnread()
                self?.objectWillChange.send()
            }
        }
        client.connect()
    }

    private func recomputeTotalUnread() {
        let total = clients.values.reduce(UInt32(0)) { $0 + $1.totalUnread }
        if totalUnreadAcrossAllAccounts != total {
            totalUnreadAcrossAllAccounts = total
        }
    }

    public var activeClient: MobileRelayClient {
        if let id = activeAccountId, let c = clients[id] { return c }
        if let first = accounts.first, let c = clients[first.id] { return c }
        return fallbackClient
    }

    public func addAccount(_ account: RelayAccount) {
        accounts.append(account)
        registerClient(for: account)
        activeAccountId = account.id
        recomputeTotalUnread()
        saveAccounts()
    }

    public func updateAccount(_ account: RelayAccount) {
        if let idx = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[idx] = account
            clients[account.id]?.updateAccount(account)
            saveAccounts()
        }
    }

    public func deleteAccount(_ account: RelayAccount) {
        clientSubscriptions.removeValue(forKey: account.id)?.cancel()
        clients[account.id]?.shutdown()
        clients.removeValue(forKey: account.id)
        MobileOfflineCacheStore.clear(accountId: account.id)
        accounts.removeAll { $0.id == account.id }
        if activeAccountId == account.id {
            activeAccountId = accounts.first?.id
        }
        recomputeTotalUnread()
        saveAccounts()
    }

    /// Parse pairing URI: wechatrelay://connect?url=https://...&token=...&fp=...&name=HK+Mac
    public static func parsePairingURI(_ raw: String) -> (name: String, service: String, url: String, token: String, fp: String)? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "wechatrelay",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let relayURL = comps.queryItems?.first(where: { $0.name == "url" })?.value,
              !relayURL.isEmpty else { return nil }
        let token = comps.queryItems?.first(where: { $0.name == "token" })?.value ?? ""
        let fp = comps.queryItems?.first(where: { $0.name == "fp" })?.value ?? ""
        let name = comps.queryItems?.first(where: { $0.name == "name" })?.value ?? "Remote Relay"
        let service = comps.queryItems?.first(where: { $0.name == "service" })?.value ?? "Remote Relay"
        return (name, service, relayURL, token, fp)
    }

    /// Deep-link pairing: wechatrelay://connect?url=https://...&token=...&fp=...&name=HK+Mac
    public func handleDeepLink(_ url: URL) -> Bool {
        guard let parsed = Self.parsePairingURI(url.absoluteString) else { return false }
        addAccount(RelayAccount(
            name: parsed.name,
            serviceLabel: parsed.service,
            relayURL: parsed.url,
            token: parsed.token,
            tlsPinnedFingerprint: parsed.fp
        ))
        return true
    }

    private func saveAccounts() {
        if let data = try? JSONEncoder().encode(accounts) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    private func loadAccounts() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([RelayAccount].self, from: data) {
            accounts = decoded
        }
    }
}
