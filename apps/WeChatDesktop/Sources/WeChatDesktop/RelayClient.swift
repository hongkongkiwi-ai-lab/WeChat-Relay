import AppKit
import AVFoundation
import Foundation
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
        didSet { UserDefaults.standard.set(relayURL, forKey: "wechat_relay_url") }
    }
    @Published var token: String {
        didSet { UserDefaults.standard.set(token, forKey: "wechat_relay_token") }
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
    @Published var totalUnread: UInt32 = 0

    @Published var contacts: [ContactEntry] = []
    @Published var friendRequests: [FriendRequest] = []
    @Published var moments: [MomentItem] = []
    @Published var favorites: [FavoriteItem] = []
    @Published var searchHits: [SearchHit] = []
    @Published var chatInfoLines: [String] = []

    @Published var quotedMessage: ChatMessage? = nil
    @Published var isLoadingMessages = false
    @Published var lastError: String? = nil
    @Published var cacheStats: CacheStats? = nil
    @Published var cachedMediaImages: [String: NSImage] = [:]
    @Published var cachedMediaURLs: [String: URL] = [:]
    @Published var loadingMediaIds: Set<String> = []

    private var wsTask: URLSessionWebSocketTask?
    private var pendingCallbacks: [String: CheckedContinuation<[String: Any], Never>] = [:]
    private var messageOffset: Int = 0
    private var reconnectDelaySeconds: UInt64 = 2
    private var isManuallyDisconnected = false
    private let session = URLSession(configuration: .default)

    private var hasAppBundle: Bool {
        Bundle.main.bundleIdentifier != nil
    }

    init() {
        let envRelay = ProcessInfo.processInfo.environment["WECHAT_RELAY_URL"]
        let envToken = ProcessInfo.processInfo.environment["WECHAT_RELAY_TOKEN"]
        self.relayURL = envRelay ?? UserDefaults.standard.string(forKey: "wechat_relay_url") ?? "http://127.0.0.1:8765"
        self.token = envToken ?? UserDefaults.standard.string(forKey: "wechat_relay_token") ?? ""
        requestNotificationPermission()
    }

    private func requestNotificationPermission() {
        guard hasAppBundle else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func updateDockBadge(_ unread: UInt32) {
        let combined = instanceUnreadCounts.isEmpty ? unread : instanceUnreadCounts.values.reduce(0, +)
        let display = max(unread, combined)
        NSApp.dockTile.badgeLabel = display > 0 ? "\(display)" : nil
    }

    private func postLocalNotification(title: String, body: String) {
        guard hasAppBundle else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    private func buildURL(path: String, queryItems: [URLQueryItem] = [], webSocket: Bool = false) -> URL? {
        let base = relayURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var comps = URLComponents(string: base) else { return nil }
        if webSocket {
            comps.scheme = (comps.scheme == "https") ? "wss" : "ws"
        }
        comps.path = (comps.path.isEmpty ? "" : comps.path) + path
        if !queryItems.isEmpty {
            comps.queryItems = queryItems
        }
        return comps.url
    }

    // MARK: WebSocket Lifecycle

    func connect() {
        disconnect()
        isManuallyDisconnected = false
        var queryItems: [URLQueryItem] = []
        if !token.isEmpty {
            queryItems.append(URLQueryItem(name: "token", value: token))
        }
        if let pid = selectedPid {
            queryItems.append(URLQueryItem(name: "pid", value: String(pid)))
        }
        guard let url = buildURL(path: "/ws", queryItems: queryItems, webSocket: true) else {
            statusMessage = "Invalid Relay URL"
            return
        }
        statusMessage = "Connecting to \(relayURL)..."
        let task = session.webSocketTask(with: url)
        wsTask = task
        task.resume()
        receiveLoop(task: task)
    }

    func disconnect() {
        isManuallyDisconnected = true
        let old = wsTask
        wsTask = nil
        old?.cancel(with: .normalClosure, reason: nil)
        isConnected = false
        for (_, cont) in pendingCallbacks {
            cont.resume(returning: ["ok": false, "error": "WebSocket disconnected"])
        }
        pendingCallbacks.removeAll()
    }

    func sendSubscribe(pid: Int32?) {
        guard let ws = wsTask, isConnected else { return }
        var payload: [String: Any] = ["kind": "subscribe"]
        if let pid {
            payload["pid"] = pid
        } else {
            payload["pid"] = NSNull()
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            ws.send(.string(text)) { _ in }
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

    private func receiveLoop(task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                // Ignore events from stale/cancelled WebSocket tasks
                guard self.wsTask === task else { return }
                switch result {
                case .success(let message):
                    if case .string(let text) = message {
                        self.handleServerMessage(text)
                    }
                    self.receiveLoop(task: task)
                case .failure(let err):
                    guard !self.isManuallyDisconnected else { return }
                    self.isConnected = false
                    let delay = self.reconnectDelaySeconds
                    self.statusMessage = "Disconnected (\(err.localizedDescription)) — reconnecting in \(delay)s..."
                    for (_, cont) in self.pendingCallbacks {
                        cont.resume(returning: ["ok": false, "error": "WebSocket disconnected"])
                    }
                    self.pendingCallbacks.removeAll()
                    self.reconnectDelaySeconds = min(self.reconnectDelaySeconds * 2, 30)
                    try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                    guard self.wsTask === task, !self.isManuallyDisconnected else { return }
                    self.connect()
                }
            }
        }
    }

    private func handleServerMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = json["kind"] as? String else { return }

        switch kind {
        case "result":
            if let reqId = json["request_id"] as? String,
               let resp = json["response"] as? [String: Any],
               let cont = pendingCallbacks.removeValue(forKey: reqId) {
                cont.resume(returning: resp)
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
        guard let type = ev["type"] as? String else { return }
        switch type {
        case "connected":
            isConnected = true
            reconnectDelaySeconds = 2
            hostName = ev["host_name"] as? String ?? "macOS Host"
            if let instRaw = ev["instances"],
               let d = try? JSONSerialization.data(withJSONObject: instRaw),
               let parsed = try? JSONDecoder().decode([WeChatInstance].self, from: d) {
                instances = parsed
                if let current = selectedPid, !parsed.contains(where: { $0.pid == current }) {
                    selectedPid = parsed.first?.pid
                } else if selectedPid == nil {
                    selectedPid = parsed.first?.pid
                }
                sendSubscribe(pid: selectedPid)
            }
            statusMessage = "Connected to \(hostName) (\(instances.count) WeChat instance\(instances.count == 1 ? "" : "s"))"
            Task {
                await loadCachedChats()
                await refreshChats()
                await loadCacheStats()
            }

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
                        body: delta.preview ?? "New WeChat message (\(delta.current_unread) unread)"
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

        // Prefer WebSocket when connected, fall back to HTTP POST /api/v1/invoke
        if let ws = wsTask, isConnected {
            let reqId = UUID().uuidString
            let payload: [String: Any] = [
                "kind": "invoke",
                "request_id": reqId,
                "command": ["tool": tool, "args": mergedArgs]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let text = String(data: data, encoding: .utf8) {
                return await withCheckedContinuation { cont in
                    pendingCallbacks[reqId] = cont
                    // 30-second timeout so callers never hang forever
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 30_000_000_000)
                        if let c = self?.pendingCallbacks.removeValue(forKey: reqId) {
                            c.resume(returning: ["ok": false, "error": "RPC request '\(tool)' timed out"])
                        }
                    }
                    ws.send(.string(text)) { [weak self] err in
                        if let err {
                            Task { @MainActor in
                                if let c = self?.pendingCallbacks.removeValue(forKey: reqId) {
                                    c.resume(returning: ["ok": false, "error": err.localizedDescription])
                                }
                            }
                        }
                    }
                }
            }
        }

        // HTTP fallback
        let base = relayURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/api/v1/invoke") else {
            return ["ok": false, "error": "Invalid Relay URL"]
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let body: [String: Any] = ["tool": tool, "args": mergedArgs]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, _) = try await session.data(for: req)
            if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return obj
            }
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
        return ["ok": false, "error": "Empty response"]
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
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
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
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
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

        let mediaType: String = msg.isVoiceMessage ? "voice" : (msg.isImageMessage || msg.isStickerMessage ? "image" : (msg.isVideoMessage ? "video" : "file"))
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
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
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
        if activeChat == chatName {
            messages = parsed
        }
    }

    func searchCache(query: String) async {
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
              let parsed = try? JSONDecoder().decode([SearchHit].self, from: d) else { return }
        searchHits = parsed
    }

    // MARK: High-Level Feature Actions

    func refreshChats(unreadOnly: Bool = false) async {
        let res = await invoke(tool: "list_recent_chats", args: ["limit": 40, "unread_only": unreadOnly])
        if let raw = res["chats"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let parsed = try? JSONDecoder().decode([ChatSession].self, from: d) {
            chats = parsed
        }
        if let total = res["total_unread"] as? Int {
            totalUnread = UInt32(max(0, total))
            updateDockBadge(totalUnread)
        }
    }

    func selectChat(_ name: String) async {
        activeChat = name
        quotedMessage = nil
        messageOffset = 0
        // Instant SQLite cache hydration first, then live WeChat sync
        await loadCachedMessages(chatName: name)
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
                }
            } else {
                messageOffset = 0
                messages = parsed
            }
        }
    }

    func sendText(_ text: String, mentionUsers: [String] = [], mentionAll: Bool = false) async {
        guard let chat = activeChat else { return }
        var args: [String: Any] = [
            "chat_name": chat,
            "messages": [text],
            "mention_users": mentionUsers,
            "mention_all": mentionAll
        ]
        if let q = quotedMessage {
            args["quote_message"] = String(q.text.prefix(40))
        }
        let res = await invoke(tool: "reply_to_messages_by_chat", args: args)
        if res["ok"] as? Bool == true {
            quotedMessage = nil
            await loadMessages(chatName: chat, appendOlder: false)
        } else {
            lastError = res["error"] as? String ?? "Failed to send message"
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
        let res = await invoke(tool: "transcribe_voice", args: [
            "chat_name": chat,
            "query": message.text
        ])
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

    func globalSearch(query: String) async {
        let res = await invoke(tool: "search_chat_messages", args: ["query": query, "limit": 30])
        if let raw = res["hits"],
           let d = try? JSONSerialization.data(withJSONObject: raw),
           let parsed = try? JSONDecoder().decode([SearchHit].self, from: d) {
            searchHits = parsed
        }
    }
}
