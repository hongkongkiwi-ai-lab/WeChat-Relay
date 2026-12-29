import AppKit
import AVFoundation
import CryptoKit
import Foundation
import Network
import Security
import UserNotifications

// MARK: - Voice Recorder Helper (AVAudioRecorder -> .m4a)

@MainActor
final class VoiceRecorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var recordingSeconds: Int = 0
    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var outputURL: URL?

    func startRecording() throws {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        } else if status == .denied || status == .restricted {
            throw NSError(domain: "VoiceRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Microphone access denied in System Settings → Privacy & Security → Microphone"])
        }
        let dir = FileManager.default.temporaryDirectory
        let url = dir.appendingPathComponent("wechat_voice_\(Int(Date().timeIntervalSince1970)).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
        let rec = try AVAudioRecorder(url: url, settings: settings)
        rec.prepareToRecord()
        guard rec.record() else {
            throw NSError(domain: "VoiceRecorder", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to start audio recording"])
        }
        recorder = rec
        outputURL = url
        recordingSeconds = 0
        isRecording = true
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.recordingSeconds += 1
            }
        }
    }

    func stopRecording() -> URL? {
        timer?.invalidate()
        timer = nil
        recorder?.stop()
        recorder = nil
        isRecording = false
        return outputURL
    }
}

// MARK: - Relay Client (2-way WebSocket + HTTP Media Upload/Download)

@MainActor
final class WeChatRelayClient: ObservableObject {
    @Published var relayURL: String {
        didSet {
            UserDefaults.standard.set(relayURL, forKey: "wechat_relay_url")
            AvatarCache.shared.configure(relayURL: relayURL, token: token)
        }
    }
    @Published var token: String {
        didSet {
            UserDefaults.standard.set(token, forKey: "wechat_relay_token")
            AvatarCache.shared.configure(relayURL: relayURL, token: token)
        }
    }
    /// Optional colon-separated SHA-256 leaf certificate fingerprint for pinning self-signed https:// / wss:// relays
    @Published var tlsPinnedFingerprint: String {
        didSet {
            UserDefaults.standard.set(tlsPinnedFingerprint, forKey: "wechat_relay_tls_fp")
            tlsDelegate.updatePinnedFingerprint(tlsPinnedFingerprint)
        }
    }
    @Published var isConnected = false
    @Published var statusMessage = "Connecting to WeChat Relay..."
    @Published var hostName = ""
    @Published var instances: [WeChatInstance] = []
    @Published var selectedPid: Int32? = nil
    @Published var instanceUnreadCounts: [Int32: UInt32] = [:]

    @Published var chats: [ChatSession] = []
    @Published var activeChat: String? = nil
    @Published var messages: [ChatMessage] = []
    @Published var messagesByChat: [String: [ChatMessage]] = [:]
    @Published var totalUnread: UInt32 = 0
    @Published var isMultiSelectMode = false
    @Published var selectedMessageIds: Set<String> = []

    @Published var contacts: [ContactEntry] = []
    @Published var friendRequests: [FriendRequest] = []
    @Published var moments: [MomentItem] = []
    @Published var favorites: [FavoriteItem] = []
    @Published var chatInfoLines: [String] = []

    @Published var quotedMessage: ChatMessage? = nil
    @Published var pendingMessages: [PendingOutgoingMessage] = []
    @Published var isLoadingMessages = false
    @Published var lastError: String? = nil
    @Published var permissionIssue: String? = nil // "screen_recording" | "accessibility"
    @Published var cacheStats: CacheStats? = nil
    @Published var cachedMediaImages: [String: NSImage] = [:]
    @Published var cachedMediaURLs: [String: URL] = [:]
    @Published var loadingMediaIds: Set<String> = []
    @Published var protocolVersion: Int = 1
    @Published var lastEventSeq: UInt64 = 0
    @Published var latencyMs: Int? = nil
    @Published var networkStatus: String = "Online"
    @Published var drafts: [String: String] = [:]
    @Published var relayProfiles: [RelayProfile] = []
    @Published private(set) var loadingQR = false
    @Published var loginQRImage: NSImage? = nil
    @Published var loginState: String? = nil

    private var wsTask: URLSessionWebSocketTask?
    private var heartbeatTask: Task<Void, Never>?
    private var offlineSaveTask: Task<Void, Never>?
    private var pendingCallbacks: [String: CheckedContinuation<[String: Any], Never>] = [:]
    private var messageOffset: Int = 0
    private var reconnectDelaySeconds: UInt64 = 1
    private var isManuallyDisconnected = false
    private var heartbeatIntervalSeconds: TimeInterval = 25
    private var lastServerActivityAt: Date = Date()
    private var lastPingSentAt: Date? = nil
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.hongkongkiwi.wechat-relay.netpath")
    private var lastPathStatus: NWPath.Status? = nil
    private var lastPathInterfaceSignature: String = ""
    private var wakeObserver: NSObjectProtocol? = nil
    private let tlsDelegate: RelayTLSDelegate
    private var notificationDelegate: WeChatNotificationDelegate? = nil
    private let session: URLSession

    private var hasAppBundle: Bool {
        Bundle.main.bundleIdentifier != nil
    }

    init() {
        let envRelay = ProcessInfo.processInfo.environment["WECHAT_RELAY_URL"]
        let envToken = ProcessInfo.processInfo.environment["WECHAT_RELAY_TOKEN"]
        let envFp = ProcessInfo.processInfo.environment["WECHAT_RELAY_TLS_FP"]
        let initialURL = envRelay ?? UserDefaults.standard.string(forKey: "wechat_relay_url") ?? "http://127.0.0.1:8765"
        let initialToken = envToken ?? UserDefaults.standard.string(forKey: "wechat_relay_token") ?? ""
        let initialFp = envFp ?? UserDefaults.standard.string(forKey: "wechat_relay_tls_fp") ?? ""
        self.relayURL = initialURL
        self.token = initialToken
        self.tlsPinnedFingerprint = initialFp
        if let savedDrafts = UserDefaults.standard.dictionary(forKey: "wechat_relay_drafts") as? [String: String] {
            self.drafts = savedDrafts
        }
        if let data = UserDefaults.standard.data(forKey: "wechat_relay_profiles"),
           let decoded = try? JSONDecoder().decode([RelayProfile].self, from: data) {
            self.relayProfiles = decoded
        }

        let delegate = RelayTLSDelegate(pinnedFingerprint: initialFp)
        self.tlsDelegate = delegate
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 35
        cfg.timeoutIntervalForResource = 120
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

        AvatarCache.shared.configure(relayURL: self.relayURL, token: self.token)
        hydrateFromOfflineCache()
        requestNotificationPermission()
        startNetworkAndWakeObservers()
    }

    private func startNetworkAndWakeObservers() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let ifaceSig = path.availableInterfaces.map { "\($0.name):\($0.type)" }.sorted().joined(separator: ",")
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prevStatus = self.lastPathStatus
                let prevSig = self.lastPathInterfaceSignature
                self.lastPathStatus = path.status
                self.lastPathInterfaceSignature = ifaceSig
                self.networkStatus = path.status == .satisfied ? "Online" : "Offline"
                guard !self.isManuallyDisconnected else { return }
                // Reconnect immediately when network recovers or switches (e.g. Wi-Fi -> Tailscale / Hotspot)
                if path.status == .satisfied && (prevStatus != .satisfied || (!prevSig.isEmpty && prevSig != ifaceSig)) {
                    self.reconnectDelaySeconds = 1
                    self.connect(resetSeq: false)
                }
            }
        }
        pathMonitor.start(queue: pathQueue)

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isManuallyDisconnected else { return }
                self.reconnectDelaySeconds = 1
                self.connect(resetSeq: false)
            }
        }
    }

    private func requestNotificationPermission() {
        guard hasAppBundle else { return }
        let center = UNUserNotificationCenter.current()
        let delegate = WeChatNotificationDelegate(client: self)
        self.notificationDelegate = delegate
        center.delegate = delegate
        let replyAction = UNTextInputNotificationAction(
            identifier: "QUICK_REPLY",
            title: "Reply",
            options: [],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Type a reply…"
        )
        let category = UNNotificationCategory(
            identifier: "WECHAT_MESSAGE",
            actions: [replyAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func updateDockBadge(_ unread: UInt32) {
        let combined = instanceUnreadCounts.isEmpty ? unread : instanceUnreadCounts.values.reduce(0, +)
        let display = max(unread, combined)
        NSApp.dockTile.badgeLabel = display > 0 ? "\(display)" : nil
    }

    private func postLocalNotification(title: String, body: String, chatName: String? = nil) {
        guard hasAppBundle else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = "WECHAT_MESSAGE"
        if let chatName {
            content.userInfo = ["chat_name": chatName]
        }
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    /// Send a quick reply to any chat (e.g., from macOS notification Quick Reply or Menubar popover).
    @discardableResult
    func sendQuickReply(chatName: String, text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let res = await invoke(tool: "reply_to_messages_by_chat", args: [
            "chat_name": chatName,
            "messages": [trimmed]
        ])
        if res["ok"] as? Bool == true {
            if activeChat == chatName {
                await loadMessages(chatName: chatName, appendOlder: false)
            }
            return true
        }
        return false
    }

    private func normalizedBaseURLString() -> String {
        var base = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if !base.contains("://") {
            let lower = base.lowercased()
            let isLocal = lower.hasPrefix("localhost")
                || lower.hasPrefix("127.")
                || lower.hasPrefix("10.")
                || lower.hasPrefix("192.168.")
                || lower.hasPrefix("100.")
                || lower.hasPrefix("172.")
            base = (isLocal ? "http://" : "https://") + base
        }
        return base
    }

    private func buildURL(path: String, queryItems: [URLQueryItem] = [], webSocket: Bool = false) -> URL? {
        let base = normalizedBaseURLString()
        guard var comps = URLComponents(string: base) else { return nil }
        if webSocket {
            comps.scheme = (comps.scheme?.lowercased() == "https" || comps.scheme?.lowercased() == "wss") ? "wss" : "ws"
        } else if comps.scheme?.lowercased() == "wss" {
            comps.scheme = "https"
        } else if comps.scheme?.lowercased() == "ws" {
            comps.scheme = "http"
        }
        comps.path = (comps.path.isEmpty ? "" : comps.path) + path
        if !queryItems.isEmpty {
            comps.queryItems = queryItems
        }
        return comps.url
    }

    private func applyAuthHeaders(to req: inout URLRequest) {
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue(token, forHTTPHeaderField: "X-Relay-Token")
        }
    }

    // MARK: WebSocket Lifecycle

    func connect(resetSeq: Bool = false) {
        teardownSocket(markManual: false)
        isManuallyDisconnected = false
        if resetSeq {
            lastEventSeq = 0
        }
        var queryItems: [URLQueryItem] = []
        if !token.isEmpty {
            queryItems.append(URLQueryItem(name: "token", value: token))
        }
        if let pid = selectedPid {
            queryItems.append(URLQueryItem(name: "pid", value: String(pid)))
        }
        if let activeChat, !activeChat.isEmpty {
            queryItems.append(URLQueryItem(name: "active_chat", value: activeChat))
        }
        if lastEventSeq > 0 {
            queryItems.append(URLQueryItem(name: "last_seq", value: String(lastEventSeq)))
        }
        guard let url = buildURL(path: "/ws", queryItems: queryItems, webSocket: true) else {
            statusMessage = "Invalid Relay URL"
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        applyAuthHeaders(to: &req)

        statusMessage = "Connecting to \(normalizedBaseURLString())..."
        let task = session.webSocketTask(with: req)
        wsTask = task
        lastServerActivityAt = Date()
        task.resume()
        receiveLoop(task: task)
        startHeartbeatLoop(task: task)
    }

    func disconnect() {
        teardownSocket(markManual: true)
    }

    private func teardownSocket(markManual: Bool) {
        if markManual {
            isManuallyDisconnected = true
        }
        heartbeatTask?.cancel()
        heartbeatTask = nil
        let old = wsTask
        wsTask = nil
        old?.cancel(with: .normalClosure, reason: nil)
        isConnected = false
        for (_, cont) in pendingCallbacks {
            cont.resume(returning: ["ok": false, "error": "WebSocket disconnected"])
        }
        pendingCallbacks.removeAll()
    }

    private func startHeartbeatLoop(task: URLSessionWebSocketTask) {
        heartbeatTask?.cancel()
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.wsTask === task else { return }
                let interval = max(10, min(self.heartbeatIntervalSeconds, 45))
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, self.wsTask === task else { return }

                // Watchdog: if no pong/event arrived for > 2.5x heartbeat interval, assume zombie tunnel socket
                let staleThreshold = max(35, interval * 2.5)
                if Date().timeIntervalSince(self.lastServerActivityAt) > staleThreshold {
                    self.statusMessage = "Connection stalled — reconnecting..."
                    task.cancel(with: .goingAway, reason: nil)
                    self.handleSocketDisconnect(task: task, reason: "Heartbeat timeout")
                    return
                }

                // Send both WebSocket protocol Ping and JSON application Ping (for Cloudflare Tunnel / NAT keepalive + RTT)
                self.lastPingSentAt = Date()
                task.sendPing { [weak self] err in
                    if let err {
                        Task { @MainActor [weak self] in
                            guard let self, self.wsTask === task else { return }
                            self.handleSocketDisconnect(task: task, reason: err.localizedDescription)
                        }
                    } else {
                        Task { @MainActor [weak self] in
                            self?.lastServerActivityAt = Date()
                        }
                    }
                }
                if let data = try? JSONSerialization.data(withJSONObject: ["kind": "ping"]),
                   let text = String(data: data, encoding: .utf8) {
                    task.send(.string(text)) { _ in }
                }
            }
        }
    }

    func sendSubscribe(pid: Int32?, activeChat chat: String? = nil) {
        guard let ws = wsTask, isConnected else { return }
        var payload: [String: Any] = ["kind": "subscribe"]
        if let pid {
            payload["pid"] = pid
        } else {
            payload["pid"] = NSNull()
        }
        let effectiveChat = chat ?? activeChat
        if let effectiveChat, !effectiveChat.isEmpty {
            payload["active_chat"] = effectiveChat
        }
        if lastEventSeq > 0 {
            payload["last_seq"] = lastEventSeq
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            ws.send(.string(text)) { _ in }
        }
    }

    /// Explicitly request missed events since `lastEventSeq` (or a full SyncSnapshot).
    func syncNow(forceRefresh: Bool = false) async {
        if let ws = wsTask, isConnected {
            var payload: [String: Any] = [
                "kind": "sync",
                "force_refresh": forceRefresh,
            ]
            if let pid = selectedPid { payload["pid"] = pid }
            if let activeChat, !activeChat.isEmpty { payload["active_chat"] = activeChat }
            if lastEventSeq > 0 && !forceRefresh { payload["since_seq"] = lastEventSeq }
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let text = String(data: data, encoding: .utf8) {
                ws.send(.string(text)) { _ in }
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

    /// Diagnostic probe against `/health` for LAN / Tailscale / Cloudflare Tunnel verification.
    func testConnection() async -> (ok: Bool, detail: String) {
        guard let url = buildURL(path: "/health") else {
            return (false, "Invalid Relay URL")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        applyAuthHeaders(to: &req)
        let started = Date()
        do {
            let (data, resp) = try await session.data(for: req)
            let rtt = Int(Date().timeIntervalSince(started) * 1000)
            guard let http = resp as? HTTPURLResponse else {
                return (false, "Non-HTTP response")
            }
            guard (200...299).contains(http.statusCode) else {
                return (false, "HTTP \(http.statusCode) (\(rtt) ms)")
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let host = obj["host"] as? String ?? "host"
                let proto = obj["protocol_version"] as? Int ?? 1
                let auth = (obj["auth_required"] as? Bool == true) ? "Auth ON" : "No Auth"
                let seq = (obj["latest_seq"] as? NSNumber)?.uint64Value ?? 0
                return (true, "OK · \(host) · v\(proto) · \(rtt) ms · \(auth) · seq #\(seq)")
            }
            return (true, "OK (\(rtt) ms)")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    func selectInstance(_ pid: Int32?) {
        guard selectedPid != pid else { return }
        selectedPid = pid
        activeChat = nil
        messages = []
        quotedMessage = nil
        messageOffset = 0
        chatInfoLines = []
        chats = []
        sendSubscribe(pid: pid)
        Task { await refreshChats() }
    }

    func refreshInstances() async {
        let res = await invoke(tool: "list_wechat_instances")
        if let raw = res["instances"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let parsed = try? JSONDecoder().decode([WeChatInstance].self, from: d) {
            instances = parsed
            if let current = selectedPid, !parsed.contains(where: { $0.pid == current }) {
                selectInstance(parsed.first?.pid)
            } else if selectedPid == nil {
                selectedPid = parsed.first?.pid
                sendSubscribe(pid: selectedPid)
            }
        }
    }

    private func handleSocketDisconnect(task: URLSessionWebSocketTask, reason: String) {
        guard self.wsTask === task, !self.isManuallyDisconnected else { return }
        self.heartbeatTask?.cancel()
        self.heartbeatTask = nil
        self.isConnected = false
        let baseDelay = self.reconnectDelaySeconds
        // Add small jitter (0-500ms) to avoid thundering herd across multiple clients
        let jitterNs = UInt64.random(in: 0...500_000_000)
        self.statusMessage = "Disconnected (\(reason)) — reconnecting in \(baseDelay)s..."
        for (_, cont) in self.pendingCallbacks {
            cont.resume(returning: ["ok": false, "error": "WebSocket disconnected"])
        }
        self.pendingCallbacks.removeAll()
        self.reconnectDelaySeconds = min(self.reconnectDelaySeconds * 2, 20)
        Task { @MainActor [weak self] in
            // If connecting to localhost failed on first attempt, auto-probe alternate local ports (8765 <-> 8766)
            if baseDelay == 1, let self, self.isLocalRelayURL() {
                if await self.discoverLocalRelay() {
                    return
                }
            }
            try? await Task.sleep(nanoseconds: baseDelay * 1_000_000_000 + jitterNs)
            guard let self, self.wsTask === task, !self.isManuallyDisconnected else { return }
            self.connect(resetSeq: false)
        }
    }

    func isLocalRelayURL() -> Bool {
        guard let host = URLComponents(string: normalizedBaseURLString())?.host else { return false }
        return ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host.lowercased())
    }

    /// Auto-discover a running local WeChat Relay across ports 8765 and 8766 (http/https).
    @discardableResult
    func discoverLocalRelay() async -> Bool {
        let current = normalizedBaseURLString()
        let candidates = [
            "http://127.0.0.1:8765",
            "http://127.0.0.1:8766",
            "https://127.0.0.1:8765",
            "https://127.0.0.1:8766",
        ].filter { $0 != current }

        for candidate in candidates {
            guard let url = URL(string: "\(candidate)/health") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 2.0
            applyAuthHeaders(to: &req)
            if let (data, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["service"] as? String) == "wechat-relay" {
                relayURL = candidate
                reconnectDelaySeconds = 1
                statusMessage = "Auto-discovered relay at \(candidate)"
                connect(resetSeq: true)
                return true
            }
        }
        return false
    }

    /// Inspect any RPC response or error text for macOS Screen Recording / Accessibility permission denials.
    private func inspectPermissions(from response: [String: Any]) {
        let code = (response["code"] as? String ?? "").lowercased()
        let err = (response["error"] as? String ?? "").lowercased()
        let combined = "\(code) \(err)"
        if combined.contains("screen_recording") || combined.contains("screen recording") {
            permissionIssue = "screen_recording"
        } else if combined.contains("accessibility") {
            permissionIssue = "accessibility"
        } else if response["ok"] as? Bool == true, response["chats"] != nil || response["messages"] != nil {
            permissionIssue = nil
        }
    }

    func openPrivacySettings(kind: String) {
        let anchor = kind == "accessibility" ? "Privacy_Accessibility" : "Privacy_ScreenCapture"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                // Ignore events from stale/cancelled WebSocket tasks
                guard self.wsTask === task else { return }
                switch result {
                case .success(let message):
                    self.lastServerActivityAt = Date()
                    if case .string(let text) = message {
                        self.handleServerMessage(text)
                    }
                    self.receiveLoop(task: task)
                case .failure(let err):
                    self.handleSocketDisconnect(task: task, reason: err.localizedDescription)
                }
            }
        }
    }

    private func handleServerMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = json["kind"] as? String else { return }

        lastServerActivityAt = Date()
        if let seqNum = (json["seq"] as? NSNumber)?.uint64Value, seqNum > lastEventSeq {
            lastEventSeq = seqNum
        }

        switch kind {
        case "result":
            if let reqId = json["request_id"] as? String,
               let resp = json["response"] as? [String: Any],
               let cont = pendingCallbacks.removeValue(forKey: reqId) {
                cont.resume(returning: resp)
            }
        case "pong":
            if let sent = lastPingSentAt {
                latencyMs = max(1, Int(Date().timeIntervalSince(sent) * 1000))
                lastPingSentAt = nil
            }
            if let latest = (json["latest_seq"] as? NSNumber)?.uint64Value, latest > lastEventSeq {
                Task { await syncNow(forceRefresh: false) }
            }
        case "event":
            handleRelayEvent(json)
        case "error":
            if let msg = json["message"] as? String {
                lastError = msg
            }
        default:
            break
        }
    }

    private func handleRelayEvent(_ ev: [String: Any]) {
        if let seqNum = (ev["seq"] as? NSNumber)?.uint64Value, seqNum > lastEventSeq {
            lastEventSeq = seqNum
        }
        guard let type = ev["type"] as? String else { return }
        switch type {
        case "connected":
            isConnected = true
            reconnectDelaySeconds = 1
            hostName = ev["host_name"] as? String ?? "macOS Host"
            protocolVersion = ev["protocol_version"] as? Int ?? 1
            if let hbMs = (ev["heartbeat_interval_ms"] as? NSNumber)?.doubleValue, hbMs >= 5000 {
                heartbeatIntervalSeconds = hbMs / 1000.0
            }
            let serverLatestSeq = (ev["latest_seq"] as? NSNumber)?.uint64Value ?? 0
            if serverLatestSeq < lastEventSeq {
                // Relay restarted — reset cursor so we accept a fresh snapshot
                lastEventSeq = serverLatestSeq
            }
            let hadPriorSeq = lastEventSeq > 0
            if let instRaw = ev["instances"],
               let d = try? JSONSerialization.data(withJSONObject: instRaw),
               let parsed = try? JSONDecoder().decode([WeChatInstance].self, from: d) {
                instances = parsed
                if let current = selectedPid, !parsed.contains(where: { $0.pid == current }) {
                    selectedPid = parsed.first?.pid
                } else if selectedPid == nil {
                    selectedPid = parsed.first?.pid
                }
                sendSubscribe(pid: selectedPid, activeChat: activeChat)
            }
            statusMessage = "Connected to \(hostName) (\(instances.count) WeChat instance\(instances.count == 1 ? "" : "s"))"
            Task {
                if !hadPriorSeq {
                    await loadCachedChats()
                    await refreshChats()
                }
                await loadCacheStats()
            }

        case "heartbeat":
            if let latest = (ev["latest_seq"] as? NSNumber)?.uint64Value, latest > lastEventSeq {
                Task { await syncNow(forceRefresh: false) }
            }

        case "subscribed":
            if let latest = (ev["latest_seq"] as? NSNumber)?.uint64Value, latest > lastEventSeq {
                lastEventSeq = latest
            }

        case "sync_snapshot":
            let evPid = (ev["pid"] as? Int).map { Int32($0) }
            if let latest = (ev["latest_seq"] as? NSNumber)?.uint64Value, latest > lastEventSeq {
                lastEventSeq = latest
            }
            if let instRaw = ev["instances"],
               let d = try? JSONSerialization.data(withJSONObject: instRaw),
               let parsed = try? JSONDecoder().decode([WeChatInstance].self, from: d),
               !parsed.isEmpty {
                instances = parsed
                if let current = selectedPid, !parsed.contains(where: { $0.pid == current }) {
                    selectedPid = parsed.first?.pid
                } else if selectedPid == nil {
                    selectedPid = parsed.first?.pid
                }
            }
            if let targetPid = selectedPid, let evPid, evPid != targetPid {
                return
            }
            if let chatsRaw = ev["chats"],
               let d = try? JSONSerialization.data(withJSONObject: chatsRaw),
               let parsed = try? JSONDecoder().decode([ChatSession].self, from: d),
               !parsed.isEmpty {
                chats = parsed
                scheduleOfflineCacheSave()
            }
            if let evTotal = (ev["total_unread"] as? UInt32) ?? (ev["total_unread"] as? Int).map({ UInt32(max(0, $0)) }) {
                if let evPid { instanceUnreadCounts[evPid] = evTotal }
                totalUnread = evTotal
                updateDockBadge(evTotal)
            }
            if let snapChat = ev["active_chat"] as? String,
               snapChat == activeChat,
               let msgsRaw = ev["messages"],
               let d = try? JSONSerialization.data(withJSONObject: msgsRaw),
               let parsed = try? JSONDecoder().decode([ChatMessage].self, from: d),
               !parsed.isEmpty {
                messages = parsed
                messagesByChat[snapChat] = parsed
                scheduleOfflineCacheSave()
            }
            statusMessage = "Connected to \(hostName) (\(instances.count) WeChat instance\(instances.count == 1 ? "" : "s"))"

        case "status_changed":
            if let instRaw = ev["instances"],
               let d = try? JSONSerialization.data(withJSONObject: instRaw),
               let parsed = try? JSONDecoder().decode([WeChatInstance].self, from: d) {
                instances = parsed
                statusMessage = "Connected to \(hostName) (\(instances.count) WeChat instance\(instances.count == 1 ? "" : "s"))"
                if let current = selectedPid, !parsed.contains(where: { $0.pid == current }) {
                    selectInstance(parsed.first?.pid)
                } else if selectedPid == nil, let first = parsed.first?.pid {
                    selectInstance(first)
                }
            }

        case "unread_update":
            let evPid = (ev["pid"] as? Int).map { Int32($0) }
            let evTotal: UInt32? = (ev["total_unread"] as? UInt32) ?? (ev["total_unread"] as? Int).map { UInt32(max(0, $0)) }
            if let evPid, let evTotal {
                instanceUnreadCounts[evPid] = evTotal
            }
            if let targetPid = selectedPid, let evPid, evPid != targetPid {
                // Update belongs to another WeChat instance; ignore for current view
                return
            }
            if let chatsRaw = ev["chats"],
               let d = try? JSONSerialization.data(withJSONObject: chatsRaw),
               let parsed = try? JSONDecoder().decode([ChatSession].self, from: d),
               !parsed.isEmpty {
                chats = parsed
                scheduleOfflineCacheSave()
            }
            if let evTotal {
                totalUnread = evTotal
                updateDockBadge(evTotal)
            }
            if let deltasRaw = ev["deltas"],
               let d = try? JSONSerialization.data(withJSONObject: deltasRaw),
               let deltas = try? JSONDecoder().decode([UnreadDelta].self, from: d) {
                for delta in deltas {
                    let prefix = instances.count > 1 && evPid != nil ? "[PID \(evPid!)] " : ""
                    postLocalNotification(
                        title: prefix + (delta.mentioned_me ? "@Me in \(delta.name)" : delta.name),
                        body: delta.preview ?? "New WeChat message (\(delta.current_unread) unread)",
                        chatName: delta.name
                    )
                    if delta.name == activeChat {
                        Task { await loadMessages(chatName: delta.name, appendOlder: false) }
                    }
                }
            }

        case "new_messages":
            let evPid = (ev["pid"] as? Int).map { Int32($0) }
            if let targetPid = selectedPid, let evPid, evPid != targetPid {
                return
            }
            if let cn = ev["chat_name"] as? String,
               cn == activeChat,
               let msgsRaw = ev["messages"],
               let d = try? JSONSerialization.data(withJSONObject: msgsRaw),
               let incoming = try? JSONDecoder().decode([ChatMessage].self, from: d),
               !incoming.isEmpty {
                let existingIds = Set(messages.map(\.id))
                let fresh = incoming.filter { !existingIds.contains($0.id) }
                if !fresh.isEmpty {
                    messages.append(contentsOf: fresh)
                }
            }

        case "message_sent":
            let evPid = (ev["pid"] as? Int).map { Int32($0) }
            if let targetPid = selectedPid, let evPid, evPid != targetPid {
                return
            }
            if let cn = ev["chat_name"] as? String, cn == activeChat {
                Task { await loadMessages(chatName: cn, appendOlder: false) }
            }

        default:
            break
        }
    }

    // MARK: RPC Invocation

    func invoke(tool: String, args: [String: Any] = [:]) async -> [String: Any] {
        var mergedArgs = args
        if mergedArgs["pid"] == nil, let pid = selectedPid {
            mergedArgs["pid"] = pid
        }
        let idempotencyKey = UUID().uuidString

        // Prefer WebSocket when connected, fall back to HTTP POST /api/v1/invoke
        if let ws = wsTask, isConnected {
            let reqId = UUID().uuidString
            let payload: [String: Any] = [
                "kind": "invoke",
                "request_id": reqId,
                "idempotency_key": idempotencyKey,
                "command": ["tool": tool, "args": mergedArgs]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let text = String(data: data, encoding: .utf8) {
                let wsRes: [String: Any] = await withCheckedContinuation { cont in
                    pendingCallbacks[reqId] = cont
                    // 30-second timeout so callers never hang forever
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 30_000_000_000)
                        if let c = self?.pendingCallbacks.removeValue(forKey: reqId) {
                            c.resume(returning: ["ok": false, "error": "RPC request '\(tool)' timed out", "_ws_retryable": true])
                        }
                    }
                    ws.send(.string(text)) { [weak self] err in
                        if let err {
                            Task { @MainActor in
                                if let c = self?.pendingCallbacks.removeValue(forKey: reqId) {
                                    c.resume(returning: ["ok": false, "error": err.localizedDescription, "_ws_retryable": true])
                                }
                            }
                        }
                    }
                }
                if (wsRes["_ws_retryable"] as? Bool) != true && (wsRes["error"] as? String) != "WebSocket disconnected" {
                    inspectPermissions(from: wsRes)
                    return wsRes
                }
            }
        }

        // HTTP fallback with idempotency_key + retry on transient tunnel/network errors (502/503/504/520..526)
        guard let url = buildURL(path: "/api/v1/invoke") else {
            return ["ok": false, "error": "Invalid Relay URL"]
        }
        let body: [String: Any] = [
            "request_id": idempotencyKey,
            "idempotency_key": idempotencyKey,
            "tool": tool,
            "args": mergedArgs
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
            req.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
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
                if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    inspectPermissions(from: obj)
                    return obj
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

    // MARK: Media Upload / Download

    func uploadFile(url fileURL: URL) async -> UploadResult? {
        guard let data = try? Data(contentsOf: fileURL) else {
            lastError = "Could not read file: \(fileURL.lastPathComponent)"
            return nil
        }
        guard let url = buildURL(path: "/api/v1/media/upload", queryItems: [
            URLQueryItem(name: "filename", value: fileURL.lastPathComponent)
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
            return try JSONDecoder().decode(UploadResult.self, from: respData)
        } catch {
            lastError = "Upload failed: \(error.localizedDescription)"
            return nil
        }
    }

    func downloadRemoteMedia(hostPath: String) async -> Data? {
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

    /// Downloads media for a chat message via the relay, caches it locally in temp dir,
    /// and decodes NSImage automatically when the payload is an image/sticker.
    func fetchAndCacheMedia(for msg: ChatMessage, chatName: String) async -> URL? {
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
            return nil
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("WeChatDesktopMedia", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = URL(fileURLWithPath: hostPath).pathExtension
        let safeExt = ext.isEmpty ? (msg.isVoiceMessage ? "m4a" : "png") : ext
        let safeHash = String(UInt(bitPattern: msg.id.hashValue), radix: 16)
        let dest = dir.appendingPathComponent("\(safeHash).\(safeExt)")
        do {
            try data.write(to: dest)
            cachedMediaURLs[msg.id] = dest
            if let img = NSImage(data: data) {
                cachedMediaImages[msg.id] = img
            }
            return dest
        } catch {
            return nil
        }
    }

    // MARK: SQLite Cache Hydration & Search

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

    func loadCacheStats() async {
        guard let obj = await cacheRequest(path: "/api/v1/cache/stats"),
              let d = try? JSONSerialization.data(withJSONObject: obj),
              let stats = try? JSONDecoder().decode(CacheStats.self, from: d) else { return }
        cacheStats = stats
    }

    func loadCachedChats() async {
        let items = selectedPid.map { [URLQueryItem(name: "pid", value: String($0))] } ?? []
        guard let obj = await cacheRequest(path: "/api/v1/cache/chats", queryItems: items),
              let raw = obj["chats"],
              let d = try? JSONSerialization.data(withJSONObject: raw),
              let parsed = try? JSONDecoder().decode([ChatSession].self, from: d),
              !parsed.isEmpty else { return }
        if chats.isEmpty {
            chats = parsed
        }
    }

    func loadCachedMessages(chatName: String) async {
        let targetPid = selectedPid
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
              let parsed = try? JSONDecoder().decode([ChatMessage].self, from: d),
              !parsed.isEmpty else { return }
        if activeChat == chatName, targetPid == selectedPid {
            messages = parsed
        }
    }

    func searchCache(query: String) async -> [SearchHit]? {
        var items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: "50")
        ]
        if let pid = selectedPid {
            items.append(URLQueryItem(name: "pid", value: String(pid)))
        }
        guard let obj = await cacheRequest(path: "/api/v1/cache/search", queryItems: items),
              let raw = obj["hits"],
              let d = try? JSONSerialization.data(withJSONObject: raw),
              let parsed = try? JSONDecoder().decode([SearchHit].self, from: d) else { return nil }
        return parsed
    }

    // MARK: High-Level Feature Actions

    func refreshChats(unreadOnly: Bool = false) async {
        let res = await invoke(tool: "list_recent_chats", args: ["limit": 40, "unread_only": unreadOnly])
        if let raw = res["chats"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let parsed = try? JSONDecoder().decode([ChatSession].self, from: d) {
            chats = parsed
            if !parsed.isEmpty {
                scheduleOfflineCacheSave()
            }
        }
        if let total = res["total_unread"] as? Int {
            totalUnread = UInt32(max(0, total))
            updateDockBadge(totalUnread)
        }
    }

    func selectChat(_ name: String) async {
        let targetPid = selectedPid
        if activeChat != name { messages = [] }
        activeChat = name
        quotedMessage = nil
        isMultiSelectMode = false
        selectedMessageIds.removeAll()
        messageOffset = 0
        if let cached = messagesByChat[name], !cached.isEmpty {
            messages = cached
        }
        sendSubscribe(pid: selectedPid, activeChat: name)
        // Instant SQLite cache hydration first, then live WeChat sync
        await loadCachedMessages(chatName: name)
        guard activeChat == name, selectedPid == targetPid else { return }
        await loadMessages(chatName: name, appendOlder: false)
    }

    func loadMessages(chatName: String, appendOlder: Bool) async {
        let targetPid = selectedPid
        isLoadingMessages = true
        defer { isLoadingMessages = false }
        let requestedOffset = appendOlder ? (messageOffset + 20) : 0
        let res = await invoke(tool: "fetch_messages_by_chat", args: [
            "chat_name": chatName,
            "limit": 30,
            "offset": requestedOffset
        ])
        // Discard stale response if user switched chat or instance while in-flight
        guard activeChat == chatName, selectedPid == targetPid else { return }
        if let raw = res["messages"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let parsed = try? JSONDecoder().decode([ChatMessage].self, from: d) {
            if appendOlder {
                if !parsed.isEmpty {
                    messageOffset = requestedOffset
                    let existingIds = Set(messages.map(\.id))
                    let uniqueOlder = parsed.filter { !existingIds.contains($0.id) }
                    messages = uniqueOlder + messages
                    messagesByChat[chatName] = messages
                    scheduleOfflineCacheSave()
                }
            } else {
                messageOffset = 0
                messages = parsed
                if !parsed.isEmpty {
                    messagesByChat[chatName] = parsed
                    scheduleOfflineCacheSave()
                }
            }
        }
    }

    func sendText(_ text: String, mentionUsers: [String] = [], mentionAll: Bool = false) async {
        guard let chat = activeChat else { return }
        let quoteText = quotedMessage.map { String($0.text.prefix(40)) }
        quotedMessage = nil
        let pending = PendingOutgoingMessage(
            id: UUID().uuidString,
            chatName: chat,
            text: text,
            mentionUsers: mentionUsers,
            mentionAll: mentionAll,
            quoteText: quoteText,
            status: .sending,
            createdAt: Date()
        )
        pendingMessages.append(pending)
        await deliverPendingMessage(pending)
    }

    func retryPendingMessage(_ item: PendingOutgoingMessage) async {
        if let idx = pendingMessages.firstIndex(where: { $0.id == item.id }) {
            pendingMessages[idx].status = .sending
            await deliverPendingMessage(pendingMessages[idx])
        }
    }

    func dismissPendingMessage(_ item: PendingOutgoingMessage) {
        pendingMessages.removeAll { $0.id == item.id }
    }

    private func deliverPendingMessage(_ item: PendingOutgoingMessage) async {
        var args: [String: Any] = [
            "chat_name": item.chatName,
            "messages": [item.text],
            "mention_users": item.mentionUsers,
            "mention_all": item.mentionAll
        ]
        if let q = item.quoteText {
            args["quote_message"] = q
        }
        let res = await invoke(tool: "reply_to_messages_by_chat", args: args)
        if res["ok"] as? Bool == true {
            pendingMessages.removeAll { $0.id == item.id }
            if activeChat == item.chatName {
                await loadMessages(chatName: item.chatName, appendOlder: false)
            }
        } else {
            let err = res["error"] as? String ?? "Failed to send message"
            if let idx = pendingMessages.firstIndex(where: { $0.id == item.id }) {
                pendingMessages[idx].status = .failed(err)
            }
        }
    }

    func sendUploadedFile(_ fileURL: URL) async {
        guard let chat = activeChat else { return }
        statusMessage = "Uploading \(fileURL.lastPathComponent)..."
        guard let uploaded = await uploadFile(url: fileURL), uploaded.ok, let remotePath = uploaded.path else {
            return
        }
        statusMessage = "Sending \(fileURL.lastPathComponent) to \(chat)..."
        let res = await invoke(tool: "reply_to_messages_by_chat", args: [
            "chat_name": chat,
            "messages": [],
            "file_paths": [remotePath]
        ])
        if res["ok"] as? Bool == true {
            statusMessage = "Sent \(fileURL.lastPathComponent)"
            await loadMessages(chatName: chat, appendOlder: false)
        } else {
            lastError = res["error"] as? String ?? "Failed to send file"
        }
    }

    func sendSticker(emojiCode: String? = nil, favoriteIndex: Int? = nil, fileURL: URL? = nil) async {
        guard let chat = activeChat else { return }
        var args: [String: Any] = ["chat_name": chat]
        if let fileURL {
            guard let uploaded = await uploadFile(url: fileURL), uploaded.ok, let remotePath = uploaded.path else { return }
            args["file_path"] = remotePath
        } else if let emojiCode {
            args["emoji_code"] = emojiCode
        } else if let favoriteIndex {
            args["favorite_index"] = favoriteIndex
        }
        let res = await invoke(tool: "send_sticker", args: args)
        if res["ok"] as? Bool == true {
            await loadMessages(chatName: chat, appendOlder: false)
        } else {
            lastError = res["error"] as? String ?? "Failed to send sticker"
        }
    }

    func transcribeVoice(message: ChatMessage) async {
        guard let chat = activeChat else { return }
        let targetPid = selectedPid
        let res = await invoke(tool: "transcribe_voice", args: [
            "chat_name": chat,
            "query": message.text
        ])
        guard activeChat == chat, selectedPid == targetPid else { return }
        if let raw = res["messages"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let parsed = try? JSONDecoder().decode([ChatMessage].self, from: d) {
            messages = parsed
        } else if res["ok"] as? Bool != true {
            lastError = res["error"] as? String ?? "Voice transcription failed"
        }
    }

    func manageChatSession(chatName: String, action: String, confirm: Bool = true) async {
        let res = await invoke(tool: "manage_chat_session", args: [
            "chat_name": chatName,
            "action": action,
            "confirm": confirm
        ])
        if res["ok"] as? Bool == true {
            await refreshChats()
        } else {
            lastError = res["error"] as? String
        }
    }

    func forwardMessage(_ msg: ChatMessage, toChats: [String]) async {
        guard let chat = activeChat, !toChats.isEmpty else { return }
        let res = await invoke(tool: "forward_message_by_chat", args: [
            "from_chat_name": chat,
            "to_chat_name": toChats,
            "query": String(msg.text.prefix(40)),
            "confirm_forward": true
        ])
        if res["ok"] as? Bool != true {
            lastError = res["error"] as? String
        }
    }

    func readChatLink(_ msg: ChatMessage) async -> URL? {
        // Fast path: direct URL inside message text
        if let range = msg.text.range(of: #"https?://[^\s]+"#, options: .regularExpression),
           let url = URL(string: String(msg.text[range])) {
            return url
        }
        guard let chat = activeChat else { return nil }
        let res = await invoke(tool: "read_chat_link", args: [
            "chat_name": chat,
            "query": String(msg.text.prefix(40))
        ])
        if let primary = res["primary_url"] as? String, let url = URL(string: primary) {
            return url
        }
        if let urls = res["urls"] as? [String], let first = urls.first, let url = URL(string: first) {
            return url
        }
        if res["ok"] as? Bool != true {
            lastError = res["error"] as? String ?? "Could not extract link URL"
        }
        return nil
    }

    func recallMessage(_ msg: ChatMessage) async {
        guard let chat = activeChat else { return }
        let res = await invoke(tool: "recall_message", args: [
            "chat_name": chat,
            "query": String(msg.text.prefix(40)),
            "confirm": true
        ])
        if res["ok"] as? Bool == true {
            await loadMessages(chatName: chat, appendOlder: false)
        } else {
            lastError = res["error"] as? String
        }
    }

    func deleteMessage(_ msg: ChatMessage) async {
        guard let chat = activeChat else { return }
        let res = await invoke(tool: "delete_message", args: [
            "chat_name": chat,
            "query": String(msg.text.prefix(40)),
            "confirm": true
        ])
        if res["ok"] as? Bool == true {
            await loadMessages(chatName: chat, appendOlder: false)
        } else {
            lastError = res["error"] as? String
        }
    }

    func favoriteMessage(_ msg: ChatMessage) async {
        guard let chat = activeChat else { return }
        let res = await invoke(tool: "favorite_message", args: [
            "chat_name": chat,
            "query": String(msg.text.prefix(40))
        ])
        if res["ok"] as? Bool != true {
            lastError = res["error"] as? String
        }
    }

    func loadChatInfo() async {
        guard let chat = activeChat else { return }
        let res = await invoke(tool: "get_chat_info", args: ["chat_name": chat])
        if let lines = res["raw_drawer_lines"] as? [String] {
            chatInfoLines = lines
        }
    }

    func loadContacts(query: String = "") async {
        var args: [String: Any] = ["limit": 100]
        if !query.isEmpty { args["query"] = query }
        let res = await invoke(tool: "list_contacts", args: args)
        if let raw = res["contacts"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let parsed = try? JSONDecoder().decode([ContactEntry].self, from: d) {
            contacts = parsed
        }
    }

    func loadFriendRequests() async {
        let res = await invoke(tool: "list_friend_requests", args: ["limit": 20])
        if let raw = res["requests"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let parsed = try? JSONDecoder().decode([FriendRequest].self, from: d) {
            friendRequests = parsed
        }
    }

    func loadMoments() async {
        let res = await invoke(tool: "read_moments", args: ["scope": "timeline", "limit": 20])
        if let raw = res["moments"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let parsed = try? JSONDecoder().decode([MomentItem].self, from: d) {
            moments = parsed
        }
    }

    func loadFavorites(query: String = "") async {
        var args: [String: Any] = ["limit": 30]
        if !query.isEmpty { args["query"] = query }
        let res = await invoke(tool: "list_favorites", args: args)
        if let raw = res["favorites"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let parsed = try? JSONDecoder().decode([FavoriteItem].self, from: d) {
            favorites = parsed
        }
    }

    func globalSearch(query: String) async -> [SearchHit]? {
        let res = await invoke(tool: "search_chat_messages", args: ["query": query, "limit": 30])
        if let raw = res["hits"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let parsed = try? JSONDecoder().decode([SearchHit].self, from: d) {
            return parsed
        }
        return nil
    }
}

// MARK: - TLS Certificate SHA-256 Pinning Delegate

/// Allows WeChatDesktop to connect securely to a self-signed `https://` / `wss://` wechat-relay
/// when the user pins the relay's SHA-256 leaf certificate fingerprint (printed on relay startup).
/// When no fingerprint is configured, falls back to standard macOS system trust evaluation.
final class RelayTLSDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var pinnedNormalized: String

    init(pinnedFingerprint: String) {
        self.pinnedNormalized = Self.normalize(pinnedFingerprint)
        super.init()
    }

    func updatePinnedFingerprint(_ fp: String) {
        lock.lock()
        self.pinnedNormalized = Self.normalize(fp)
        lock.unlock()
    }

    private static func normalize(_ s: String) -> String {
        s.uppercased().filter { $0.isHexDigit }
    }

    func urlSession(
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
        let expected = pinnedNormalized
        lock.unlock()

        // No custom pin -> standard macOS CA trust (Cloudflare Tunnel, Let's Encrypt, Tailscale HTTPS)
        guard !expected.isEmpty else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let derData = SecCertificateCopyData(leaf) as Data
        let digest = SHA256.hash(data: derData)
        let actualHex = digest.map { String(format: "%02X", $0) }.joined()

        if actualHex == expected {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

/// Handles macOS notification inline Quick Reply and click-to-open-chat actions.
final class WeChatNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private weak var client: WeChatRelayClient?

    init(client: WeChatRelayClient) {
        self.client = client
        super.init()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let chatName = response.notification.request.content.userInfo["chat_name"] as? String
        if response.actionIdentifier == "QUICK_REPLY",
           let textResp = response as? UNTextInputNotificationResponse,
           let chatName {
            let replyText = textResp.userText
            Task { @MainActor [weak self] in
                await self?.client?.sendQuickReply(chatName: chatName, text: replyText)
                completionHandler()
            }
            return
        }
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier, let chatName {
            Task { @MainActor [weak self] in
                NSApp.activate(ignoringOtherApps: true)
                await self?.client?.selectChat(chatName)
                completionHandler()
            }
            return
        }
        completionHandler()
    }
}

struct RelayProfile: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var relayURL: String
    var token: String
    var tlsPinnedFingerprint: String
}

extension WeChatRelayClient {
    func draft(for chatName: String) -> String {
        drafts[chatName] ?? ""
    }

    func setDraft(_ text: String, for chatName: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if drafts.removeValue(forKey: chatName) != nil {
                UserDefaults.standard.set(drafts, forKey: "wechat_relay_drafts")
            }
        } else if drafts[chatName] != text {
            drafts[chatName] = text
            UserDefaults.standard.set(drafts, forKey: "wechat_relay_drafts")
        }
    }

    func saveCurrentProfile(name: String) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return }
        if let idx = relayProfiles.firstIndex(where: { $0.name.caseInsensitiveCompare(cleanName) == .orderedSame }) {
            relayProfiles[idx].relayURL = relayURL
            relayProfiles[idx].token = token
            relayProfiles[idx].tlsPinnedFingerprint = tlsPinnedFingerprint
        } else {
            relayProfiles.append(RelayProfile(
                name: cleanName,
                relayURL: relayURL,
                token: token,
                tlsPinnedFingerprint: tlsPinnedFingerprint
            ))
        }
        persistProfiles()
    }

    func switchToProfile(_ profile: RelayProfile) {
        relayURL = profile.relayURL
        token = profile.token
        tlsPinnedFingerprint = profile.tlsPinnedFingerprint
        hydrateFromOfflineCache(forceReplace: true)
        connect(resetSeq: true)
    }

    func hydrateFromOfflineCache(forceReplace: Bool = false) {
        guard let snapshot = OfflineDiskCache.shared.loadSnapshot(for: relayURL) else {
            if forceReplace {
                chats = []
                messages = []
                messagesByChat = [:]
            }
            return
        }
        if forceReplace || chats.isEmpty {
            chats = snapshot.chats
        }
        if forceReplace || messagesByChat.isEmpty {
            messagesByChat = snapshot.messagesByChat
        }
        if let current = activeChat, let cached = snapshot.messagesByChat[current], (forceReplace || messages.isEmpty) {
            messages = cached
        }
    }

    func scheduleOfflineCacheSave() {
        offlineSaveTask?.cancel()
        let urlSnapshot = relayURL
        let chatsSnapshot = chats
        let messagesSnapshot = messagesByChat
        offlineSaveTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            OfflineDiskCache.shared.saveSnapshot(
                profileURL: urlSnapshot,
                chats: chatsSnapshot,
                messagesByChat: messagesSnapshot
            )
        }
    }

    func deleteProfile(_ profile: RelayProfile) {
        relayProfiles.removeAll { $0.id == profile.id }
        persistProfiles()
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(relayProfiles) {
            UserDefaults.standard.set(data, forKey: "wechat_relay_profiles")
        }
    }

    func fetchLoginQR() async {
        guard !loadingQR else { return }
        loadingQR = true
        loginQRImage = nil
        loginState = nil
        defer { loadingQR = false }
        let res = await invoke(tool: "get_login_qr", args: [:])
        if let state = res["login_state"] as? String {
            loginState = state
        }
        if let b64 = res["image_base64"] as? String,
           let data = Data(base64Encoded: b64),
           let img = NSImage(data: data) {
            loginQRImage = img
        } else if let err = res["error"] as? String {
            loginState = err
        }
    }
}
