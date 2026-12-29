import Foundation
import SwiftUI
import Network
import CryptoKit
import AVFoundation

// MARK: - TLS SHA-256 Leaf Certificate Pinning Delegate

public final class MobileRelayTLSDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var pinnedSha256Hex: String?

    public init(pinnedFingerprint: String?) {
        self.pinnedSha256Hex = Self.normalize(pinnedFingerprint)
    }

    public func updatePinnedFingerprint(_ fp: String?) {
        lock.lock()
        self.pinnedSha256Hex = Self.normalize(fp)
        lock.unlock()
    }

    private static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let hex = raw.replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return hex.count == 64 ? hex : nil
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
        let expected = pinnedSha256Hex
        lock.unlock()

        guard let expected else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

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
    @Published public var searchHits: [MobileSearchHit] = []
    @Published public var cacheStats: MobileCacheStats? = nil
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

    public var totalUnread: UInt32 {
        chats.reduce(0) { acc, c in
            if let cnt = c.unread_count, cnt > 0 { return acc + cnt }
            return acc + (c.unread ? 1 : 0)
        }
    }

    private var wsTask: URLSessionWebSocketTask?
    private var heartbeatTask: Task<Void, Never>?
    private var pendingCallbacks: [String: CheckedContinuation<[String: Any], Never>] = [:]
    private var isManuallyDisconnected = false
    private var reconnectDelaySeconds: UInt64 = 1
    private var lastServerActivityAt: Date = Date()
    private var lastPingSentAt: Date? = nil
    private var messageOffset: Int = 0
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
        startPathMonitor()
    }

    deinit {
        pathMonitor.cancel()
        heartbeatTask?.cancel()
        wsTask?.cancel(with: .goingAway, reason: nil)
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

    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let sig = path.availableInterfaces.map { "\($0.name):\($0.type)" }.sorted().joined(separator: ",")
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prev = self.lastPathSig
                self.lastPathSig = sig
                if path.status == .satisfied && !self.isManuallyDisconnected {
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
        var items = queryItems
        if !account.token.isEmpty {
            items.append(URLQueryItem(name: "token", value: account.token))
        }
        if !items.isEmpty { comps.queryItems = items }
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
        if let active = activeChat { q.append(URLQueryItem(name: "active_chat", value: active)) }
        if lastEventSeq > 0 { q.append(URLQueryItem(name: "last_seq", value: String(lastEventSeq))) }

        guard let url = buildURL(path: "/ws", queryItems: q, webSocket: true) else {
            statusMessage = "Invalid relay URL"
            return
        }

        statusMessage = "Connecting to \(account.name)..."
        var req = URLRequest(url: url)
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
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, !Task.isCancelled, let ws = self.wsTask else { break }
                if Date().timeIntervalSince(self.lastServerActivityAt) > 65 {
                    self.handleDisconnect(reason: "Connection stalled — reconnecting...")
                    break
                }
                self.lastPingSentAt = Date()
                try? await ws.send(.string(#"{"kind":"ping"}"#))
            }
        }
    }

    private func handleDisconnect(reason: String) {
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
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard let self, !self.isManuallyDisconnected, !self.isConnected else { return }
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
                    handleDisconnect(reason: "Disconnected — retrying...")
                }
                return
            }
        }
    }

    private func handleIncomingJSON(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = obj["kind"] as? String else { return }

        if let seqNum = obj["seq"] as? NSNumber {
            lastEventSeq = max(lastEventSeq, seqNum.uint64Value)
        }

        switch kind {
        case "pong":
            if let sent = lastPingSentAt {
                latencyMs = max(1, Int(Date().timeIntervalSince(sent) * 1000))
                lastPingSentAt = nil
            }
        case "result":
            if let reqId = obj["request_id"] as? String,
               let resp = obj["response"] as? [String: Any],
               let cont = pendingCallbacks.removeValue(forKey: reqId) {
                cont.resume(returning: resp)
            }
        case "event":
            guard let event = obj["event"] as? [String: Any],
                  let type = event["type"] as? String else { return }
            switch type {
            case "connected":
                isConnected = true
                reconnectDelaySeconds = 1
                hostName = (event["host_name"] as? String) ?? account.name
                protocolVersion = (event["protocol_version"] as? Int) ?? 1
                statusMessage = "Connected · \(hostName)"
                if let rawInst = event["instances"],
                   let d = try? JSONSerialization.data(withJSONObject: rawInst),
                   let decoded = try? JSONDecoder().decode([MobileWeChatInstance].self, from: d) {
                    instances = decoded
                }
                Task { await refreshChats() }
            case "sync_snapshot":
                if let rawChats = event["chats"],
                   let d = try? JSONSerialization.data(withJSONObject: rawChats),
                   let decoded = try? JSONDecoder().decode([MobileChatSession].self, from: d) {
                    chats = decoded
                }
            case "new_messages":
                if let chatName = event["chat_name"] as? String, chatName == activeChat,
                   let rawMsgs = event["messages"],
                   let d = try? JSONSerialization.data(withJSONObject: rawMsgs),
                   let decoded = try? JSONDecoder().decode([MobileChatMessage].self, from: d) {
                    let existingIds = Set(messages.map(\.id))
                    let fresh = decoded.filter { !existingIds.contains($0.id) }
                    if !fresh.isEmpty { messages.append(contentsOf: fresh) }
                }
                Task { await refreshChats() }
            case "unread_updates":
                Task { await refreshChats() }
            case "message_sent":
                if let chatName = event["chat_name"] as? String, chatName == activeChat {
                    Task { await loadMessages(chatName: chatName, reset: true) }
                }
            default:
                break
            }
        default:
            break
        }
    }

    public func invoke(tool: String, args: [String: Any] = [:], idempotencyKey: String? = nil) async -> [String: Any] {
        var payloadArgs = args
        if let pid = selectedPid, payloadArgs["pid"] == nil {
            payloadArgs["pid"] = pid
        }

        if isConnected, let ws = wsTask {
            let reqId = UUID().uuidString
            var cmdObj = payloadArgs
            cmdObj["tool"] = tool
            var frame: [String: Any] = [
                "kind": "invoke",
                "request_id": reqId,
                "command": cmdObj
            ]
            if let key = idempotencyKey { frame["idempotency_key"] = key }

            if let data = try? JSONSerialization.data(withJSONObject: frame),
               let jsonStr = String(data: data, encoding: .utf8) {
                let res: [String: Any] = await withCheckedContinuation { cont in
                    pendingCallbacks[reqId] = cont
                    Task {
                        do {
                            try await ws.send(.string(jsonStr))
                        } catch {
                            if let c = self.pendingCallbacks.removeValue(forKey: reqId) {
                                c.resume(returning: ["ok": false, "error": error.localizedDescription])
                            }
                        }
                    }
                    Task {
                        try? await Task.sleep(nanoseconds: 25_000_000_000)
                        if let c = self.pendingCallbacks.removeValue(forKey: reqId) {
                            c.resume(returning: ["ok": false, "error": "Request timed out"])
                        }
                    }
                }
                if (res["ok"] as? Bool) == true || (res["error"] as? String) != "Disconnected" {
                    return res
                }
            }
        }

        // HTTP Fallback with Idempotency-Key
        guard let url = buildURL(path: "/api/v1/invoke") else {
            return ["ok": false, "error": "Invalid relay URL"]
        }
        var cmdObj = payloadArgs
        cmdObj["tool"] = tool
        var body: [String: Any] = ["command": cmdObj]
        if let key = idempotencyKey { body["idempotency_key"] = key }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = idempotencyKey { req.setValue(key, forHTTPHeaderField: "Idempotency-Key") }
        applyAuthHeaders(to: &req)
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, _) = try await session.data(for: req)
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return json
            }
            return ["ok": false, "error": "Invalid JSON response"]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    // MARK: - High-Level Actions

    public func refreshChats(unreadOnly: Bool = false) async {
        let res = await invoke(tool: "list_recent_chats", args: ["limit": 50, "unread_only": unreadOnly])
        if let raw = res["chats"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let decoded = try? JSONDecoder().decode([MobileChatSession].self, from: d) {
            chats = decoded
        }
    }

    public func selectChat(_ name: String) async {
        activeChat = name
        quotedMessage = nil
        messageOffset = 0
        if let ws = wsTask, isConnected {
            var sub: [String: Any] = ["kind": "subscribe", "active_chat": name]
            if let pid = selectedPid { sub["pid"] = pid }
            if let data = try? JSONSerialization.data(withJSONObject: sub),
               let str = String(data: data, encoding: .utf8) {
                try? await ws.send(.string(str))
            }
        }
        await loadMessages(chatName: name, reset: true)
    }

    public func loadMessages(chatName: String, reset: Bool = false) async {
        isLoadingMessages = true
        defer { isLoadingMessages = false }
        if reset { messageOffset = 0 }
        let res = await invoke(tool: "fetch_messages_by_chat", args: [
            "chat_name": chatName,
            "limit": 40,
            "offset": messageOffset
        ])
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
        }
    }

    public func sendMessage(text: String, filePaths: [String] = []) async {
        guard let chatName = activeChat else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty || !filePaths.isEmpty else { return }

        let idempKey = UUID().uuidString
        let pending = MobilePendingMessage(
            id: idempKey,
            chatName: chatName,
            text: clean.isEmpty ? "[Attachment]" : clean,
            quotedText: quotedMessage?.text,
            createdAt: Date(),
            state: .sending
        )
        pendingMessages.append(pending)
        let quote = quotedMessage
        quotedMessage = nil
        isSending = true
        defer { isSending = false }

        var args: [String: Any] = ["chat_name": chatName]
        if !clean.isEmpty { args["messages"] = [clean] }
        if !filePaths.isEmpty { args["file_paths"] = filePaths }
        if let q = quote {
            args["quote_message"] = String(q.text.prefix(40))
            if let sender = q.sender_name { args["quote_sender"] = sender }
        }

        let res = await invoke(tool: "reply_to_messages_by_chat", args: args, idempotencyKey: idempKey)
        if (res["ok"] as? Bool) == true {
            pendingMessages.removeAll { $0.id == idempKey }
            setDraft("", for: chatName)
            await loadMessages(chatName: chatName, reset: true)
        } else {
            let err = (res["error"] as? String) ?? "Send failed"
            if let idx = pendingMessages.firstIndex(where: { $0.id == idempKey }) {
                pendingMessages[idx].state = .failed(err)
            }
            lastError = err
        }
    }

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
            let (respData, _) = try await session.data(for: req)
            if let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
               let path = json["path"] as? String {
                return path
            }
        } catch {
            lastError = error.localizedDescription
        }
        return nil
    }

    public func loadContacts(query: String = "") async {
        let res = await invoke(tool: "list_contacts", args: ["query": query, "limit": 100])
        if let raw = res["contacts"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let decoded = try? JSONDecoder().decode([MobileContactEntry].self, from: d) {
            contacts = decoded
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

    public func loadMoments() async {
        let res = await invoke(tool: "read_moments", args: ["limit": 20])
        if let raw = res["moments"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let decoded = try? JSONDecoder().decode([MobileMomentItem].self, from: d) {
            moments = decoded
        }
    }

    public func searchMessages(query: String, live: Bool = false) async {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { searchHits = []; return }
        if !live, let url = buildURL(path: "/api/v1/cache/search", queryItems: [
            URLQueryItem(name: "q", value: clean),
            URLQueryItem(name: "limit", value: "50")
        ]) {
            var req = URLRequest(url: url)
            applyAuthHeaders(to: &req)
            if let (data, _) = try? await session.data(for: req),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
                let host = (obj["host_name"] as? String) ?? "relay"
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

    private let storageKey = "wechat_mobile_relay_accounts_v1"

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
            let client = MobileRelayClient(account: acc)
            clients[acc.id] = client
            client.connect()
        }
    }

    public var activeClient: MobileRelayClient {
        if let id = activeAccountId, let c = clients[id] { return c }
        if let first = accounts.first, let c = clients[first.id] { return c }
        let fallback = MobileRelayClient(account: RelayAccount(name: "Default", relayURL: "http://127.0.0.1:8765"))
        return fallback
    }

    public var totalUnreadAcrossAllAccounts: UInt32 {
        clients.values.reduce(0) { $0 + $1.totalUnread }
    }

    public func addAccount(_ account: RelayAccount) {
        accounts.append(account)
        let client = MobileRelayClient(account: account)
        clients[account.id] = client
        client.connect()
        activeAccountId = account.id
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
        clients[account.id]?.disconnect(manual: true)
        clients.removeValue(forKey: account.id)
        accounts.removeAll { $0.id == account.id }
        if activeAccountId == account.id {
            activeAccountId = accounts.first?.id
        }
        saveAccounts()
    }

    /// Deep-link pairing: wechatrelay://connect?url=https://...&token=...&fp=...&name=HK+Mac
    public func handleDeepLink(_ url: URL) -> Bool {
        guard url.scheme == "wechatrelay",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let relayURL = comps.queryItems?.first(where: { $0.name == "url" })?.value,
              !relayURL.isEmpty else { return false }
        let token = comps.queryItems?.first(where: { $0.name == "token" })?.value ?? ""
        let fp = comps.queryItems?.first(where: { $0.name == "fp" })?.value ?? ""
        let name = comps.queryItems?.first(where: { $0.name == "name" })?.value ?? "Remote Relay"
        let service = comps.queryItems?.first(where: { $0.name == "service" })?.value ?? "Remote Relay"
        addAccount(RelayAccount(
            name: name,
            serviceLabel: service,
            relayURL: relayURL,
            token: token,
            tlsPinnedFingerprint: fp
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
