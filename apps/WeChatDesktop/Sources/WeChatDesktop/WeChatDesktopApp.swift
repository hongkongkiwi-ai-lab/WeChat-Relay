import AppKit
import SwiftUI

enum AppTab: Hashable {
    case chats
    case contacts
    case favorites
    case moments
    case search
    case settings
}

@main
struct WeChatDesktopApp: App {
    @StateObject private var client = WeChatRelayClient()
    @ObservedObject private var displaySettings = WeChatDisplaySettings.shared

    @ObservedObject private var lockManager = BiometricLockManager.shared

    var body: some Scene {
        WindowGroup("WeChat Relay") {
            RootWorkspaceView(client: client, displaySettings: displaySettings)
                .environment(\.wechatFontScale, displaySettings.fontScale)
                .frame(minWidth: 640, minHeight: 480)
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                    client.connect()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 720)
        .commands {
            CommandGroup(after: .toolbar) {
                Button("Zoom In") {
                    displaySettings.zoomIn()
                }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(displaySettings.fontScale >= WeChatDisplaySettings.maxScale)

                Button("Zoom Out") {
                    displaySettings.zoomOut()
                }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(displaySettings.fontScale <= WeChatDisplaySettings.minScale)

                Button("Actual Size") {
                    displaySettings.resetZoom()
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(displaySettings.fontScale == 1.0)

                Divider()
            }
        }

        MenuBarExtra {
            Group {
                if lockManager.isLocked {
                    BiometricLockOverlay(lockManager: lockManager)
                        .frame(width: 360, height: 420)
                } else {
                    WeChatMenuBarPopover(client: client)
                }
            }
            .environment(\.wechatFontScale, displaySettings.fontScale)
        } label: {
            let unread = lockManager.isLocked ? 0 : client.totalUnread
            HStack(spacing: 3) {
                Image(systemName: client.isConnected ? "message.badge.waveform.fill" : "message.badge.waveform")
                    .accessibilityLabel(client.isConnected ? "WeChat Relay Connected" : "WeChat Relay Disconnected")
                if unread > 0 {
                    Text(unread > 99 ? "99+" : "\(unread)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}

struct RootWorkspaceView: View {
    @ObservedObject var client: WeChatRelayClient
    @ObservedObject var displaySettings: WeChatDisplaySettings
    @ObservedObject private var lockManager = BiometricLockManager.shared
    @State private var selectedTab: AppTab = .chats
    @State private var chatSearch = ""
    @State private var keyMonitor: Any? = nil

    var body: some View {
        HStack(spacing: 0) {
            // Official macOS WeChat 4.x Dark Icon Rail (60pt wide, #2E2E2E)
            VStack(spacing: 10) {
                // Distinct WeChat Relay Brand Mark + Connection Status Dot
                ZStack(alignment: .bottomTrailing) {
                    WeChatRelayLogoView(size: 36)
                    Circle()
                        .fill(client.isConnected ? WeChatTheme.green : WeChatTheme.badgeRed)
                        .frame(width: 10, height: 10)
                        .overlay(Circle().stroke(WeChatTheme.railBackground, lineWidth: 1.5))
                        .offset(x: 2, y: 2)
                }
                .padding(.top, 30)
                .help("WeChat Relay — \(client.statusMessage)")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("WeChat Relay")
                .accessibilityValue(client.isConnected ? "Connected to \(client.hostName)" : client.statusMessage)

                RailButton(
                    icon: selectedTab == .chats ? "message.fill" : "message",
                    title: "Chats",
                    active: selectedTab == .chats,
                    badge: client.totalUnread
                ) {
                    selectedTab = .chats
                }

                RailButton(
                    icon: selectedTab == .contacts ? "person.2.fill" : "person.2",
                    title: "Contacts",
                    active: selectedTab == .contacts,
                    badge: UInt32(client.friendRequests.count)
                ) {
                    selectedTab = .contacts
                }

                RailButton(
                    icon: selectedTab == .favorites ? "cube.fill" : "cube",
                    title: "Favorites",
                    active: selectedTab == .favorites
                ) {
                    selectedTab = .favorites
                }

                RailButton(
                    icon: "camera.aperture",
                    title: "Moments",
                    active: selectedTab == .moments
                ) {
                    selectedTab = .moments
                }

                RailButton(
                    icon: "magnifyingglass",
                    title: "Global Search",
                    active: selectedTab == .search
                ) {
                    selectedTab = .search
                }

                Spacer()

                // Multi-Instance PID Switcher (when 2+ WeChat clients run on host Mac)
                if client.instances.count > 1 {
                    Menu {
                        ForEach(client.instances) { inst in
                            let label = inst.active_chat.map { "PID \(inst.pid) — \($0)" } ?? "PID \(inst.pid) — \(inst.title)"
                            let unread = client.instanceUnreadCounts[inst.pid] ?? 0
                            let suffix = unread > 0 ? " (\(unread))" : ""
                            Button("\(label)\(suffix)\(client.selectedPid == inst.pid ? " ✓" : "")") {
                                client.selectInstance(inst.pid)
                            }
                        }
                        Divider()
                        Button("Refresh Instances") {
                            Task { await client.refreshInstances() }
                        }
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 16))
                                .foregroundStyle(Color.white.opacity(0.8))
                            if let pid = client.selectedPid {
                                Text("\(pid)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Color.white.opacity(0.65))
                                    .lineLimit(1)
                            }
                        }
                        .frame(width: 50, height: 38)
                        .accessibilityElement(children: .ignore)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .frame(width: 46)
                    .help("Switch WeChat Instance (\(client.instances.count) running)")
                    .accessibilityLabel("Switch WeChat Instance, \(client.instances.count) running")
                    .accessibilityValue(client.selectedPid.map { "PID \($0)" } ?? "Auto")
                }

                if abs(displaySettings.fontScale - 1.0) > 0.005 {
                    Button {
                        displaySettings.resetZoom()
                    } label: {
                        Text(displaySettings.percentageLabel)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.85))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .background(Color.white.opacity(0.14))
                            .cornerRadius(4)
                    }
                    .buttonStyle(.plain)
                    .help("Click or press ⌘0 to reset text zoom to 100%")
                }

                RailButton(
                    icon: "gearshape",
                    title: "Settings",
                    active: selectedTab == .settings
                ) {
                    selectedTab = .settings
                }
                .padding(.bottom, 16)
            }
            .frame(width: 60)
            .background(WeChatTheme.railBackground)

            // Main Content Area
            VStack(spacing: 0) {
                // Permissions / Connection Setup Banner
                if let issue = client.permissionIssue {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        let permission = issue == "accessibility" ? "Accessibility" : "Screen Recording"
                        Text(client.isLocalRelayURL() ? "Allow \(permission)." : "Allow \(permission) on the host Mac.")
                            .wechatFont(12, weight: .medium)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if client.isLocalRelayURL() {
                            Button("System Settings") { client.openPrivacySettings(kind: issue) }
                                .buttonStyle(.borderedProminent)
                                .tint(WeChatTheme.chatSelection)
                                .controlSize(.small)
                                .fixedSize()
                        }
                        Button("Retry") {
                            client.permissionIssue = nil
                            Task { await client.refreshChats() }
                        }
                        .controlSize(.small)
                    }
                    .font(.system(size: 13))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.orange.opacity(0.14))
                    .accessibilityElement(children: .contain)
                    Divider()
                } else if !client.isConnected {
                    HStack(spacing: 10) {
                        Image(systemName: "wifi.exclamationmark")
                            .foregroundStyle(WeChatTheme.badgeRed)
                            .accessibilityHidden(true)
                        Text(client.statusMessage)
                            .wechatFont(12)
                            .foregroundStyle(WeChatTheme.metadata)
                            .help(client.statusMessage)
                            .lineLimit(2)
                            .truncationMode(.tail)
                        Spacer()
                        Button("Reconnect") { client.connect(resetSeq: false) }
                        .controlSize(.small)
                        Button("Settings") {
                            selectedTab = .settings
                        }
                        .controlSize(.small)
                    }
                    .font(.system(size: 13))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(WeChatTheme.badgeRed.opacity(0.08))
                    .accessibilityElement(children: .contain)
                    Divider()
                }

                Group {
                    switch selectedTab {
                    case .chats:
                        ChatWorkspace(client: client, searchText: $chatSearch)
                    case .contacts:
                        ContactsTabView(client: client, selectedTab: $selectedTab)
                    case .favorites:
                        FavoritesTabView(client: client)
                    case .moments:
                        MomentsTabView(client: client)
                    case .search:
                        GlobalSearchTabView(client: client, selectedTab: $selectedTab)
                    case .settings:
                        SettingsTabView(client: client)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .wechatFont(13)
        .disabled(lockManager.isLocked)
        .accessibilityHidden(lockManager.isLocked)
        .overlay {
            if lockManager.isLocked {
                BiometricLockOverlay(lockManager: lockManager)
            }
        }
        .onAppear {
            installWorkspaceShortcuts()
            if lockManager.isLocked {
                lockManager.authenticate()
            }
        }
        .onDisappear {
            if let monitor = keyMonitor {
                NSEvent.removeMonitor(monitor)
                keyMonitor = nil
            }
        }
        .alert("WeChat Relay Notice", isPresented: Binding(
            get: { client.lastError != nil },
            set: { if !$0 { client.lastError = nil } }
        )) {
            Button("OK") { client.lastError = nil }
        } message: {
            Text(client.lastError ?? "")
        }
    }

    private func installWorkspaceShortcuts() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard !lockManager.isLocked, event.window?.isMainWindow == true,
                  event.window?.attachedSheet == nil else { return event }
            let isCmd = flags.contains(.command) && !flags.contains(.control) && !flags.contains(.option)
            guard isCmd, let chars = event.charactersIgnoringModifiers?.lowercased() else { return event }
            switch chars {
            case "=":
                displaySettings.zoomIn()
                return nil
            case "1":
                Task { @MainActor in selectedTab = .chats }
                return nil
            case "2":
                Task { @MainActor in selectedTab = .contacts }
                return nil
            case "3":
                Task { @MainActor in selectedTab = .favorites }
                return nil
            case "4":
                Task { @MainActor in selectedTab = .moments }
                return nil
            case "5", "k":
                Task { @MainActor in selectedTab = .search }
                return nil
            case "6", ",":
                Task { @MainActor in selectedTab = .settings }
                return nil
            default:
                return event
            }
        }
    }
}

struct RailButton: View {
    let icon: String
    let title: String
    let active: Bool
    var badge: UInt32 = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .regular))
                    .foregroundStyle(active ? .white : Color.white.opacity(0.8))
                    .frame(width: 38, height: 38)
                    .background(active ? WeChatTheme.chatSelection : .clear, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(alignment: .leading) {
                        if active { Capsule().fill(.white).frame(width: 3, height: 18) }
                    }
                    .contentShape(Rectangle())
                if badge > 0 {
                    Text(badge > 99 ? "99+" : "\(badge)")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, badge > 9 ? 4.5 : 0)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(WeChatTheme.badgeRed)
                        .clipShape(Capsule())
                        .offset(x: 4, y: 0)
                }
            }
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(badge > 0 ? "\(badge) unread" : "")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct BiometricLockOverlay: View {
    @ObservedObject var lockManager: BiometricLockManager

    var body: some View {
        ZStack {
            WeChatTheme.chatCanvas
                .ignoresSafeArea()
            VStack(spacing: 16) {
                WeChatRelayLogoView(size: 56)
                Text("WeChat Relay Locked")
                    .wechatFont(18, weight: .semibold)
                    .multilineTextAlignment(.center)
                Text("Authenticate with Touch ID or your Mac password to continue.")
                    .wechatFont(13)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
                if let err = lockManager.authError {
                    Text(err)
                        .font(.system(size: 11.5))
                        .foregroundStyle(WeChatTheme.badgeRed)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 280)
                }
                Button {
                    lockManager.authenticate()
                } label: {
                    Label(
                        lockManager.isAuthenticating ? "Authenticating…" : "Unlock WeChat Relay",
                        systemImage: "lock.open"
                    )
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(WeChatTheme.chatSelection)
                .disabled(lockManager.isAuthenticating)
            }
            .padding(22)
            .background(WeChatTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .shadow(color: Color.black.opacity(0.18), radius: 24, y: 10)
        }
    }
}

// MARK: - macOS Menubar Extra Popover (Unread Chats + Inline Quick Reply)

struct WeChatMenuBarPopover: View {
    @ObservedObject var client: WeChatRelayClient
    @State private var replyingChat: String? = nil
    @State private var quickReplyText: String = ""
    @State private var sendingReply: Bool = false
    @State private var sentFeedback: String? = nil

    private var prioritizedChats: [ChatSession] {
        let unread = client.chats.filter { $0.unread || ($0.unread_count ?? 0) > 0 }
        let read = client.chats.filter { !($0.unread || ($0.unread_count ?? 0) > 0) }
        return Array((unread + read).prefix(7))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    WeChatRelayLogoView(size: 24)
                    Circle()
                        .fill(client.isConnected ? WeChatTheme.green : WeChatTheme.badgeRed)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
                        .offset(x: 1, y: 1)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("WeChat Relay")
                        .wechatFont(13, weight: .semibold)
                    Text(client.isConnected ? "\(client.hostName) · \(client.latencyMs.map { "\($0)ms" } ?? "Connected")" : client.statusMessage)
                        .wechatFont(10.5)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    Task {
                        if client.isConnected {
                            await client.refreshChats()
                        } else if !(await client.discoverLocalRelay()) {
                            client.connect()
                        }
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .wechatFont(12)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(client.isConnected ? "Refresh chats" : "Reconnect or discover relay")
                .help(client.isConnected ? "Refresh chats" : "Reconnect / Auto-Discover")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if prioritizedChats.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: client.isConnected ? "checkmark.bubble" : "wifi.slash")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                    Text(client.isConnected ? "No recent chats loaded" : "Disconnected from WeChat Relay")
                        .wechatFont(12)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(prioritizedChats) { chat in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    HStack(spacing: 8) {
                                        WeChatAvatar(name: chat.name, size: 28, cornerRadius: 4)
                                        VStack(alignment: .leading, spacing: 1) {
                                            HStack(spacing: 4) {
                                                Text(chat.name)
                                                    .wechatFont(13, weight: chat.unread ? .semibold : .regular)
                                                    .lineLimit(1)
                                                Spacer()
                                                if let count = chat.unread_count, count > 0 {
                                                    Text("\(count)")
                                                        .font(.system(size: 10, weight: .bold))
                                                        .foregroundStyle(.white)
                                                        .padding(.horizontal, 5)
                                                        .padding(.vertical, 1)
                                                        .background(WeChatTheme.badgeRed)
                                                        .clipShape(Capsule())
                                                }
                                            }
                                            if let preview = chat.preview, !preview.isEmpty {
                                                Text(preview)
                                                    .wechatFont(12)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                    }
                                    .actionButton("Open \(chat.name), \(chat.unread_count ?? 0) unread, \(chat.preview ?? "")") {
                                        NSApp.activate(ignoringOtherApps: true)
                                        NSApp.windows.first(where: { $0.title == "WeChat Relay" || $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
                                        Task { await client.selectChat(chat.name) }
                                    }
                                    Button {
                                        if replyingChat == chat.name {
                                            replyingChat = nil
                                        } else {
                                            replyingChat = chat.name
                                            quickReplyText = ""
                                            sentFeedback = nil
                                        }
                                    } label: {
                                        Image(systemName: "arrowshape.turn.up.left")
                                            .wechatFont(12)
                                            .foregroundStyle(replyingChat == chat.name ? WeChatTheme.actionText : WeChatTheme.metadata)
                                            .frame(width: 28, height: 28)
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Quick reply to \(chat.name)")
                                    .help("Quick Reply")
                                }

                                if replyingChat == chat.name {
                                    HStack(spacing: 6) {
                                        TextField("Reply…", text: $quickReplyText)
                                            .accessibilityLabel("Reply to \(chat.name)")
                                            .textFieldStyle(.roundedBorder)
                                            .wechatFont(12)
                                            .onSubmit { submitQuickReply(to: chat.name) }
                                        Button(sendingReply ? "…" : "Send") {
                                            submitQuickReply(to: chat.name)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(WeChatTheme.chatSelection)
                                        .controlSize(.small)
                                        .disabled(sendingReply || quickReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                    }
                                    .padding(.leading, 36)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 280)
            }

            if let sentFeedback {
                Text(sentFeedback)
                    .wechatFont(12)
                    .foregroundStyle(WeChatTheme.actionText)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }

            Divider()

            HStack {
                Button("Open WeChat Relay") {
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.windows.first(where: { $0.title == "WeChat Relay" || $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
                }
                .buttonStyle(.borderless)
                .wechatFont(12)
                Spacer()
                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .wechatFont(12)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(width: 360)
    }

    private func submitQuickReply(to chatName: String) {
        let text = quickReplyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sendingReply else { return }
        sendingReply = true
        Task {
            let ok = await client.sendQuickReply(chatName: chatName, text: text)
            sendingReply = false
            if ok {
                quickReplyText = ""
                replyingChat = nil
                sentFeedback = "Sent to \(chatName)"
            } else {
                sentFeedback = "Failed to send to \(chatName)"
            }
        }
    }
}
