import SwiftUI
import PhotosUI
import AVFoundation
import UniformTypeIdentifiers

// MARK: - Root Adaptive Navigation (iPadOS NavigationSplitView + iPhone TabView + Biometric Lock)

public struct MobileRootView: View {
    @ObservedObject public var manager: RelayAccountManager
    @StateObject private var lockManager = MobileAppLockManager()
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: Int = 2 // Chats default (like WhatsApp)
    @State private var showAccountSwitcher = false

    // iPad NavigationSplitView state
    public enum SidebarSection: String, CaseIterable, Identifiable {
        case chats = "Chats"
        case updates = "Updates"
        case contacts = "Contacts"
        case favorites = "Favorites"
        case search = "Search"
        case settings = "Settings"

        public var id: String { rawValue }
        public var icon: String {
            switch self {
            case .chats: return "message.fill"
            case .updates: return "circle.dashed.inset.filled"
            case .contacts: return "person.2.fill"
            case .favorites: return "star.square.on.square"
            case .search: return "magnifyingglass"
            case .settings: return "gearshape.fill"
            }
        }
    }

    @State private var sidebarSection: SidebarSection? = .chats
    @State private var splitSelectedChat: String? = nil

    public init(manager: RelayAccountManager) {
        self.manager = manager
    }

    public var body: some View {
        let client = manager.activeClient

        ZStack {
            Group {
                if horizontalSizeClass == .regular {
                    iPadSplitView(client: client)
                } else {
                    iPhoneTabView(client: client)
                }
            }
            .tint(MobileTheme.green)
            .sheet(isPresented: $showAccountSwitcher) {
                AccountSwitcherSheet(manager: manager)
            }
            .onOpenURL { url in
                _ = manager.handleDeepLink(url)
            }
            .onChange(of: manager.activeAccountId) { _, _ in
                splitSelectedChat = nil
            }
            .alert(
                "Error",
                isPresented: Binding(
                    get: { client.lastError != nil },
                    set: { if !$0 { client.lastError = nil } }
                )
            ) {
                Button("OK", role: .cancel) { client.lastError = nil }
            } message: {
                Text(client.lastError ?? "")
            }

            if lockManager.isLocked {
                lockOverlayView
                    .transition(.opacity)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background:
                lockManager.lockIfEnabled()
            case .active:
                if lockManager.isLocked {
                    Task { await lockManager.authenticate() }
                }
            default:
                break
            }
        }
        .task {
            if lockManager.isLocked {
                await lockManager.authenticate()
            }
        }
    }

    private func iPhoneTabView(client: MobileRelayClient) -> some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                MobileMomentsView(client: client)
            }
            .tabItem { Label("Updates", systemImage: "circle.dashed.inset.filled") }
            .tag(0)

            NavigationStack {
                MobileContactsView(client: client)
            }
            .tabItem { Label("Contacts", systemImage: "person.2.fill") }
            .badge(client.friendRequests.count)
            .tag(1)

            NavigationStack {
                MobileChatsListView(
                    manager: manager,
                    client: client,
                    showAccountSwitcher: $showAccountSwitcher,
                    selectedChatBinding: nil
                )
            }
            .tabItem { Label("Chats", systemImage: "message.fill") }
            .badge(Int(manager.totalUnreadAcrossAllAccounts))
            .tag(2)

            NavigationStack {
                MobileSearchView(client: client)
            }
            .tabItem { Label("Search", systemImage: "magnifyingglass") }
            .tag(3)

            NavigationStack {
                MobileSettingsView(manager: manager, client: client, lockManager: lockManager)
            }
            .tabItem { Label("Settings", systemImage: "gearshape.fill") }
            .tag(4)
        }
    }

    private func iPadSplitView(client: MobileRelayClient) -> some View {
        NavigationSplitView {
            List(SidebarSection.allCases, selection: $sidebarSection) { section in
                NavigationLink(value: section) {
                    Label(section.rawValue, systemImage: section.icon)
                }
                .badge(
                    section == .chats
                        ? Int(manager.totalUnreadAcrossAllAccounts)
                        : (section == .contacts ? client.friendRequests.count : 0)
                )
            }
            .navigationTitle(client.account.name)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showAccountSwitcher = true
                    } label: {
                        Image(systemName: "arrow.left.arrow.right.circle")
                    }
                    .accessibilityLabel("Switch relay account")
                }
            }
        } content: {
            switch sidebarSection ?? .chats {
            case .chats:
                MobileChatsListView(
                    manager: manager,
                    client: client,
                    showAccountSwitcher: $showAccountSwitcher,
                    selectedChatBinding: $splitSelectedChat
                )
            case .updates:
                MobileMomentsView(client: client)
            case .contacts:
                MobileContactsView(client: client, selectedChatBinding: $splitSelectedChat)
            case .favorites:
                MobileFavoritesView(client: client)
            case .search:
                MobileSearchView(client: client, selectedChatBinding: $splitSelectedChat)
            case .settings:
                MobileSettingsView(manager: manager, client: client, lockManager: lockManager)
            }
        } detail: {
            if let chatName = splitSelectedChat {
                MobileChatDetailView(client: client, chatName: chatName)
                    .id("\(client.id.uuidString)-\(chatName)")
            } else {
                ContentUnavailableView(
                    "Select a Chat",
                    systemImage: "message.fill",
                    description: Text("Choose a conversation from the list to view and reply.")
                )
            }
        }
    }

    private var lockOverlayView: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()
            VStack(spacing: 20) {
                Image(systemName: lockManager.biometryIcon)
                    .font(.system(size: 56))
                    .foregroundStyle(MobileTheme.green)
                Text("WeChat Relay Locked")
                    .font(.title2.weight(.semibold))
                Text("Unlock with \(lockManager.biometryLabel) to continue.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let err = lockManager.authError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(MobileTheme.badgeRed)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                Button {
                    Task { await lockManager.authenticate() }
                } label: {
                    Label("Unlock with \(lockManager.biometryLabel)", systemImage: lockManager.biometryIcon)
                        .font(.headline)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(MobileTheme.green)
            }
            .padding()
        }
    }
}

// MARK: - Account Switcher Pill & Sheet (Multi-Account / Multi-Relay)

public struct AccountSwitcherSheet: View {
    @ObservedObject var manager: RelayAccountManager
    @Environment(\.dismiss) private var dismiss
    @State private var showAddAccount = false

    public var body: some View {
        NavigationStack {
            List {
                Section("Connected Relay Accounts (\(manager.accounts.count))") {
                    ForEach(manager.accounts) { acc in
                        let c = manager.clients[acc.id]
                        let isActive = manager.activeAccountId == acc.id
                        Button {
                            manager.activeAccountId = acc.id
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Circle()
                                    .fill((c?.isConnected ?? false) ? MobileTheme.green : MobileTheme.badgeRed)
                                    .frame(width: 10, height: 10)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(acc.name).font(.headline).foregroundStyle(.primary)
                                        Text(acc.serviceLabel)
                                            .font(.caption2)
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(MobileTheme.green.opacity(0.14))
                                            .foregroundStyle(MobileTheme.green)
                                            .clipShape(Capsule())
                                    }
                                    Text(acc.relayURL).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if let unread = c?.totalUnread, unread > 0 {
                                    Text("\(unread)")
                                        .font(.caption.bold())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(MobileTheme.green)
                                        .clipShape(Capsule())
                                }
                                if isActive {
                                    Image(systemName: "checkmark").foregroundStyle(MobileTheme.green)
                                }
                            }
                        }
                    }
                    .onDelete { offsets in
                        for idx in offsets {
                            manager.deleteAccount(manager.accounts[idx])
                        }
                    }
                }
            }
            .navigationTitle("Switch Account")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { showAddAccount = true } label: { Image(systemName: "plus") }
                }
            }
            .sheet(isPresented: $showAddAccount) {
                AddEditRelayAccountSheet(manager: manager, existing: nil)
            }
        }
    }
}

public struct AddEditRelayAccountSheet: View {
    @ObservedObject var manager: RelayAccountManager
    let existing: RelayAccount?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var bonjourBrowser = MobileBonjourBrowser()

    @State private var name: String = ""
    @State private var serviceLabel: String = "WhatsApp / WeChat Relay"
    @State private var relayURL: String = "https://"
    @State private var token: String = ""
    @State private var tlsPin: String = ""
    @State private var showQRScanner = false
    @State private var scanFeedback: String? = nil

    public var body: some View {
        NavigationStack {
            Form {
                Section("Quick Pairing") {
                    Button {
                        showQRScanner = true
                    } label: {
                        Label("Scan Pairing QR Code", systemImage: "qrcode.viewfinder")
                    }
                    if let feedback = scanFeedback {
                        Text(feedback).font(.caption).foregroundStyle(MobileTheme.green)
                    }
                }

                Section {
                    if bonjourBrowser.discoveredRelays.isEmpty {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Searching LAN for `_wechat-relay._tcp`...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(bonjourBrowser.discoveredRelays) { relay in
                            Button {
                                if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    name = relay.name
                                }
                                relayURL = relay.urlString
                                scanFeedback = "Filled LAN relay: \(relay.urlString)"
                            } label: {
                                HStack {
                                    Image(systemName: "bonjour")
                                        .foregroundStyle(MobileTheme.green)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(relay.name).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                        Text(relay.urlString).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("Use")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(MobileTheme.green)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Discovered on LAN (Bonjour)")
                }

                Section("Account Identity") {
                    TextField("Account Name (e.g. HK Personal Mac)", text: $name)
                    TextField("Label (e.g. WhatsApp Relay, WeChat Work)", text: $serviceLabel)
                }
                Section("Remote Relay Endpoint (VPN-Less HTTPS/WSS)") {
                    TextField("https://relay.yourdomain.com", text: $relayURL)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    SecureField("Bearer Token (recommended)", text: $token)
                    TextField("TLS SHA-256 Pin (optional for self-signed)", text: $tlsPin)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                Section {
                    Text("Tip: Run `scripts/start-tunnel.sh` on your overseas Mac — connects over standard HTTPS port 443 without needing a VPN.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(existing == nil ? "Add Relay Account" : "Edit Relay Account")
            .onAppear {
                if let e = existing {
                    name = e.name
                    serviceLabel = e.serviceLabel
                    relayURL = e.relayURL
                    token = e.token
                    tlsPin = e.tlsPinnedFingerprint
                }
                bonjourBrowser.startBrowsing()
            }
            .onDisappear {
                bonjourBrowser.stopBrowsing()
            }
            .sheet(isPresented: $showQRScanner) {
                MobileQRScannerSheet { code in
                    if let parsed = RelayAccountManager.parsePairingURI(code) {
                        name = parsed.name
                        serviceLabel = parsed.service
                        relayURL = parsed.url
                        token = parsed.token
                        tlsPin = parsed.fp
                        scanFeedback = "Paired from QR: \(parsed.name)"
                    } else if code.hasPrefix("http://") || code.hasPrefix("https://") {
                        relayURL = code
                        scanFeedback = "Filled URL from QR"
                    } else {
                        scanFeedback = "Unrecognized QR format"
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let acc = RelayAccount(
                            id: existing?.id ?? UUID(),
                            name: cleanName.isEmpty ? "Remote Relay" : cleanName,
                            serviceLabel: serviceLabel.trimmingCharacters(in: .whitespacesAndNewlines),
                            relayURL: relayURL.trimmingCharacters(in: .whitespacesAndNewlines),
                            token: token.trimmingCharacters(in: .whitespacesAndNewlines),
                            tlsPinnedFingerprint: tlsPin.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                        if existing == nil {
                            manager.addAccount(acc)
                        } else {
                            manager.updateAccount(acc)
                        }
                        dismiss()
                    }
                    .disabled(relayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

// MARK: - WhatsApp-Style Chats List

public struct MobileChatsListView: View {
    @ObservedObject var manager: RelayAccountManager
    @ObservedObject var client: MobileRelayClient
    @Binding var showAccountSwitcher: Bool
    var selectedChatBinding: Binding<String?>?

    @State private var searchText: String = ""
    @State private var filter: Int = 0 // 0 = All, 1 = Unread, 2 = Groups
    @State private var showNewGroup = false
    @State private var newGroupName = ""
    @State private var newGroupMembers = ""

    private var filteredChats: [MobileChatSession] {
        let base = client.chats.filter { c in
            if filter == 1 && !c.unread { return false }
            if filter == 2 && !c.isGroupLike { return false }
            if searchText.isEmpty { return true }
            let q = searchText.lowercased()
            return c.name.lowercased().contains(q) || (c.preview?.lowercased().contains(q) ?? false)
        }
        let pinned = base.filter(\.pinned)
        let regular = base.filter { !$0.pinned }
        return pinned + regular
    }

    private var parsedGroupMembers: [String] {
        newGroupMembers
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    public var body: some View {
        VStack(spacing: 0) {
            // WhatsApp-style Filter Chips (All / Unread / Groups)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    FilterChip(title: "All", active: filter == 0) { filter = 0 }
                    FilterChip(title: "Unread", active: filter == 1) { filter = 1 }
                    FilterChip(title: "Groups", active: filter == 2) { filter = 2 }
                    if client.instances.count > 1 {
                        Menu {
                            Button("Auto (Frontmost)") { client.selectedPid = nil; client.connect() }
                            ForEach(client.instances) { inst in
                                Button("PID \(inst.pid) · \(inst.active_chat ?? inst.title)") {
                                    client.selectedPid = inst.pid
                                    client.connect()
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "square.stack.3d.up")
                                Text(client.selectedPid.map { "PID \($0)" } ?? "All PIDs")
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(MobileTheme.subtleSurface)
                            .clipShape(Capsule())
                        }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }

            List(filteredChats) { chat in
                Group {
                    if let binding = selectedChatBinding {
                        Button {
                            binding.wrappedValue = chat.name
                        } label: {
                            MobileChatRow(client: client, chat: chat)
                        }
                        .listRowBackground(binding.wrappedValue == chat.name ? MobileTheme.green.opacity(0.12) : nil)
                    } else {
                        NavigationLink(value: chat) {
                            MobileChatRow(client: client, chat: chat)
                        }
                    }
                }
                .swipeActions(edge: .leading) {
                    Button {
                        Task {
                            _ = await client.invoke(tool: "manage_chat_session", args: [
                                "chat_name": chat.name,
                                "action": chat.unread ? "mark_read" : "mark_unread"
                            ])
                            await client.refreshChats()
                        }
                    } label: {
                        Label(chat.unread ? "Read" : "Unread", systemImage: "envelope.badge")
                    }.tint(MobileTheme.linkBlue)

                    Button {
                        Task {
                            _ = await client.invoke(tool: "manage_chat_session", args: [
                                "chat_name": chat.name,
                                "action": chat.pinned ? "unpin" : "pin"
                            ])
                            await client.refreshChats()
                        }
                    } label: {
                        Label(chat.pinned ? "Unpin" : "Pin", systemImage: "pin.fill")
                    }.tint(.gray)
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        Task {
                            let res = await client.invoke(tool: "manage_chat_session", args: [
                                "chat_name": chat.name,
                                "action": "hide",
                                "confirm": true
                            ])
                            if res["ok"] as? Bool != true {
                                client.lastError = res["error"] as? String ?? "Failed to archive chat"
                            }
                            await client.refreshChats()
                        }
                    } label: {
                        Label("Archive", systemImage: "archivebox.fill")
                    }
                    Button {
                        Task {
                            _ = await client.invoke(tool: "manage_chat_session", args: [
                                "chat_name": chat.name,
                                "action": chat.muted ? "unmute" : "mute"
                            ])
                            await client.refreshChats()
                        }
                    } label: {
                        Label(chat.muted ? "Unmute" : "Mute", systemImage: "bell.slash.fill")
                    }.tint(.orange)
                }
            }
            .listStyle(.plain)
            .refreshable {
                await client.refreshChats()
            }
        }
        .searchable(text: $searchText, prompt: "Search chats...")
        .navigationTitle("Chats")
        .navigationDestination(for: MobileChatSession.self) { chat in
            MobileChatDetailView(client: client, chatName: chat.name)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    showAccountSwitcher = true
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(client.isConnected ? MobileTheme.green : MobileTheme.badgeRed)
                            .frame(width: 8, height: 8)
                        Text(client.account.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(MobileTheme.subtleSurface)
                    .clipShape(Capsule())
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showNewGroup = true } label: { Image(systemName: "square.and.pencil") }
            }
        }
        .sheet(isPresented: $showNewGroup) {
            NavigationStack {
                Form {
                    TextField("Group Name (optional)", text: $newGroupName)
                    TextField("Members (comma-separated, at least 2)", text: $newGroupMembers)
                    if parsedGroupMembers.count < 2 {
                        Text("Enter at least 2 member names separated by commas.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("New Group")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showNewGroup = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Create") {
                            let members = parsedGroupMembers
                            let gName = newGroupName
                            showNewGroup = false
                            newGroupName = ""
                            newGroupMembers = ""
                            Task {
                                _ = await client.createGroupChat(name: gName, members: members)
                            }
                        }
                        .disabled(parsedGroupMembers.count < 2)
                    }
                }
            }
        }
    }
}

struct FilterChip: View {
    let title: String
    let active: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(active ? MobileTheme.green.opacity(0.18) : MobileTheme.subtleSurface)
                .foregroundStyle(active ? MobileTheme.green : .secondary)
                .clipShape(Capsule())
        }
    }
}

struct MobileAvatarView: View {
    @ObservedObject var client: MobileRelayClient
    let name: String
    let size: CGFloat

    private var color: Color {
        let palette: [Color] = [
            Color(red: 0.16, green: 0.62, blue: 0.56),
            Color(red: 0.22, green: 0.52, blue: 0.84),
            Color(red: 0.85, green: 0.45, blue: 0.28),
            Color(red: 0.55, green: 0.38, blue: 0.78),
            Color(red: 0.26, green: 0.68, blue: 0.42)
        ]
        var h = 0
        for u in name.unicodeScalars { h = (h &* 31) &+ Int(u.value) }
        return palette[abs(h) % palette.count]
    }

    var body: some View {
        Group {
            if let img = client.cachedAvatars[name] {
                Image(platformImage: img).resizable().scaledToFill()
            } else {
                ZStack {
                    color
                    Text(String(name.prefix(1)).uppercased())
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task { await client.loadAvatar(for: name) }
    }
}

struct MobileChatRow: View {
    @ObservedObject var client: MobileRelayClient
    let chat: MobileChatSession

    var body: some View {
        let localDraft = client.draft(for: chat.name)
        HStack(spacing: 12) {
            MobileAvatarView(client: client, name: chat.name, size: 50)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(chat.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    if let t = chat.time {
                        Text(t)
                            .font(.caption)
                            .foregroundStyle(chat.unread ? MobileTheme.green : .secondary)
                    }
                }
                HStack(spacing: 6) {
                    if !localDraft.isEmpty {
                        Text("Draft: \(localDraft)")
                            .font(.subheadline)
                            .foregroundStyle(MobileTheme.badgeRed)
                            .lineLimit(1)
                    } else if chat.mentioned_me {
                        Text("[You were mentioned] \(chat.preview ?? "")")
                            .font(.subheadline)
                            .foregroundStyle(MobileTheme.badgeRed)
                            .lineLimit(1)
                    } else {
                        Text(chat.preview ?? "")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if chat.pinned {
                        Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary)
                    }
                    if chat.muted {
                        Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(.secondary)
                    }
                    if chat.unread {
                        let cnt = chat.unread_count ?? 1
                        Text(cnt > 99 ? "99+" : "\(cnt)")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(chat.muted ? Color.gray : MobileTheme.green)
                            .clipShape(Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - WhatsApp-Style Chat Detail View (Voice, Media, File Picker, Mentions, Retry/Dismiss)

public struct MobileChatDetailView: View {
    @ObservedObject var client: MobileRelayClient
    let chatName: String

    @StateObject private var voiceRecorder = MobileVoiceRecorder()
    @StateObject private var audioPlayer = MobileAudioPlayer()

    @State private var draftText: String = ""
    @State private var selectedPhotoItem: PhotosPickerItem? = nil
    @State private var showFileImporter = false
    @State private var showForwardAlert = false
    @State private var forwardTarget = ""
    @State private var messageToForward: MobileChatMessage? = nil
    @State private var showChatInfo = false
    @State private var showMentionBar = false
    @State private var pendingMentionUsers: [String] = []
    @State private var pendingMentionAll: Bool = false
    @State private var lightboxImage: PlatformImage? = nil
    @State private var lightboxURL: URL? = nil
    @State private var showLightbox = false

    private var mentionCandidates: [String] {
        var set = Set<String>()
        if let members = client.chatInfo?.members {
            for m in members where !m.isEmpty { set.insert(m) }
        }
        for msg in client.messages {
            if let s = msg.sender_name, !s.isEmpty, !msg.isSelf {
                set.insert(s)
            }
        }
        return Array(set).sorted()
    }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        Button("Load Older Messages") {
                            Task { await client.loadMessages(chatName: chatName, reset: false) }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)

                        ForEach(client.messages) { msg in
                            MobileMessageBubble(
                                client: client,
                                chatName: chatName,
                                msg: msg,
                                audioPlayer: audioPlayer,
                                onForward: {
                                    messageToForward = msg
                                    showForwardAlert = true
                                },
                                onOpenLightbox: { img, url in
                                    lightboxImage = img
                                    lightboxURL = url
                                    showLightbox = true
                                }
                            )
                            .id(msg.id)
                        }

                        // Optimistic / Failed Pending Messages with Retry & Dismiss
                        ForEach(client.pendingMessages.filter { $0.chatName == chatName }) { pending in
                            HStack {
                                Spacer(minLength: 48)
                                VStack(alignment: .trailing, spacing: 4) {
                                    Text(pending.text)
                                        .padding(.horizontal, 12).padding(.vertical, 8)
                                        .background(MobileTheme.selfBubble.opacity(0.85))
                                        .clipShape(RoundedRectangle(cornerRadius: 16))
                                    switch pending.state {
                                    case .sending:
                                        HStack(spacing: 6) {
                                            ProgressView().scaleEffect(0.6)
                                            Text("Sending...").font(.caption2).foregroundStyle(.secondary)
                                            Button {
                                                client.dismissPendingMessage(pending)
                                            } label: {
                                                Image(systemName: "xmark.circle")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    case .sent:
                                        Image(systemName: "checkmark").font(.caption2).foregroundStyle(.secondary)
                                    case .failed(let err):
                                        HStack(spacing: 8) {
                                            Text(err)
                                                .font(.caption2)
                                                .foregroundStyle(MobileTheme.badgeRed)
                                                .lineLimit(1)
                                            Button {
                                                Task { await client.retryPendingMessage(pending) }
                                            } label: {
                                                Label("Retry", systemImage: "arrow.clockwise")
                                                    .font(.caption2.weight(.semibold))
                                            }
                                            .foregroundStyle(MobileTheme.green)
                                            Button {
                                                client.dismissPendingMessage(pending)
                                            } label: {
                                                Image(systemName: "xmark.circle.fill")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }
                            }
                            .id(pending.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
                .background(MobileTheme.chatCanvas)
                .onChange(of: client.messages.count) { _, _ in
                    if let last = client.messages.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }

            // Quoted Reply Banner
            if let q = client.quotedMessage {
                HStack {
                    Rectangle().fill(MobileTheme.green).frame(width: 3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(q.sender_name ?? (q.isSelf ? "You" : chatName))
                            .font(.caption.bold())
                            .foregroundStyle(MobileTheme.green)
                        Text(q.text).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { client.quotedMessage = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(MobileTheme.surface)
            }

            // @Mention Quick-Insert Bar
            if showMentionBar || draftText.hasSuffix("@") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Button {
                            pendingMentionAll = true
                            if !draftText.hasSuffix("@") { draftText += "@" }
                            draftText += "All "
                            showMentionBar = false
                        } label: {
                            Text("@All")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(MobileTheme.green.opacity(0.18))
                                .foregroundStyle(MobileTheme.green)
                                .clipShape(Capsule())
                        }
                        ForEach(mentionCandidates, id: \.self) { member in
                            Button {
                                if !pendingMentionUsers.contains(member) {
                                    pendingMentionUsers.append(member)
                                }
                                if !draftText.hasSuffix("@") { draftText += "@" }
                                draftText += "\(member) "
                                showMentionBar = false
                            } label: {
                                Text("@\(member)")
                                    .font(.caption)
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(MobileTheme.subtleSurface)
                                    .foregroundStyle(.primary)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                }
                .background(MobileTheme.surface)
            }

            // Active Voice Recording Bar OR Standard Composer Bar
            if voiceRecorder.isRecording {
                HStack(spacing: 12) {
                    Button(role: .destructive) {
                        voiceRecorder.cancelRecording()
                    } label: {
                        Image(systemName: "trash.fill")
                            .font(.title3)
                            .foregroundStyle(MobileTheme.badgeRed)
                    }
                    HStack(spacing: 6) {
                        Circle()
                            .fill(MobileTheme.badgeRed)
                            .frame(width: 10, height: 10)
                        Text(String(format: "Recording %02d:%02d", voiceRecorder.recordingSeconds / 60, voiceRecorder.recordingSeconds % 60))
                            .font(.subheadline.monospacedDigit())
                    }
                    Spacer()
                    Button {
                        if let fileURL = voiceRecorder.stopRecording() {
                            Task {
                                if let data = try? Data(contentsOf: fileURL),
                                   let remotePath = await client.uploadMedia(data: data, filename: fileURL.lastPathComponent) {
                                    await client.sendMessage(text: "", filePaths: [remotePath])
                                }
                                try? FileManager.default.removeItem(at: fileURL)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(MobileTheme.green)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(MobileTheme.surface)
            } else {
                HStack(spacing: 8) {
                    PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                        Image(systemName: "photo.on.rectangle")
                            .font(.title3)
                            .foregroundStyle(MobileTheme.green)
                    }
                    .onChange(of: selectedPhotoItem) { _, newItem in
                        guard let item = newItem else { return }
                        Task {
                            if let data = try? await item.loadTransferable(type: Data.self),
                               let remotePath = await client.uploadMedia(data: data, filename: "photo_\(Int(Date().timeIntervalSince1970)).jpg") {
                                await client.sendMessage(text: "", filePaths: [remotePath])
                            }
                            selectedPhotoItem = nil
                        }
                    }

                    Button {
                        showFileImporter = true
                    } label: {
                        Image(systemName: "paperclip")
                            .font(.title3)
                            .foregroundStyle(MobileTheme.green)
                    }

                    Button {
                        showMentionBar.toggle()
                    } label: {
                        Image(systemName: "at")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(showMentionBar ? MobileTheme.green : .secondary)
                    }

                    TextField("Message", text: $draftText, axis: .vertical)
                        .lineLimit(1...5)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(MobileTheme.subtleSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .onChange(of: draftText) { _, val in
                            client.setDraft(val, for: chatName)
                        }

                    if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            voiceRecorder.startRecording()
                        } label: {
                            Image(systemName: "mic.circle.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(MobileTheme.green)
                        }
                    } else {
                        Button {
                            let txt = draftText
                            let mentions = pendingMentionUsers
                            let mentionAll = pendingMentionAll
                            draftText = ""
                            pendingMentionUsers = []
                            pendingMentionAll = false
                            showMentionBar = false
                            Task {
                                await client.sendMessage(
                                    text: txt,
                                    mentionUsers: mentions,
                                    mentionAll: mentionAll
                                )
                            }
                        } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(MobileTheme.green)
                        }
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(MobileTheme.surface)
            }
        }
        .navigationTitle(chatName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showChatInfo = true
                } label: {
                    Image(systemName: "info.circle")
                }
            }
        }
        .task {
            draftText = client.draft(for: chatName)
            await client.selectChat(chatName)
        }
        .onDisappear {
            audioPlayer.stop()
            voiceRecorder.cancelRecording()
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.movie, .pdf, .audio, .data, .item],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let fileURL = urls.first else { return }
            Task {
                let accessed = fileURL.startAccessingSecurityScopedResource()
                defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: fileURL),
                   let remotePath = await client.uploadMedia(data: data, filename: fileURL.lastPathComponent) {
                    await client.sendMessage(text: "", filePaths: [remotePath])
                }
            }
        }
        .sheet(isPresented: $showChatInfo) {
            MobileChatInfoSheet(client: client, chatName: chatName)
        }
        .sheet(isPresented: $showLightbox) {
            if let img = lightboxImage {
                MobileMediaLightboxView(image: img, title: chatName, fileURL: lightboxURL)
            }
        }
        .alert("Forward Message", isPresented: $showForwardAlert) {
            TextField("Target chat name", text: $forwardTarget)
            Button("Cancel", role: .cancel) {}
            Button("Send") {
                guard let m = messageToForward, !forwardTarget.isEmpty else { return }
                let target = forwardTarget
                forwardTarget = ""
                Task {
                    await client.forwardMessage(m, fromChat: chatName, toChats: [target])
                }
            }
        }
    }
}

struct MobileMessageBubble: View {
    @ObservedObject var client: MobileRelayClient
    let chatName: String
    let msg: MobileChatMessage
    @ObservedObject var audioPlayer: MobileAudioPlayer
    let onForward: () -> Void
    let onOpenLightbox: (PlatformImage, URL?) -> Void

    var body: some View {
        if msg.isSystem {
            Text(msg.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12).padding(.vertical, 4)
                .background(MobileTheme.subtleSurface.opacity(0.8))
                .clipShape(Capsule())
                .frame(maxWidth: .infinity)
        } else {
            HStack {
                if msg.isSelf { Spacer(minLength: 56) }
                VStack(alignment: msg.isSelf ? .trailing : .leading, spacing: 3) {
                    if !msg.isSelf, let sender = msg.sender_name, !sender.isEmpty {
                        Text(sender)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(MobileTheme.whatsappTeal)
                    }
                    if let quoted = msg.quoted_text, !quoted.isEmpty {
                        Text(quoted)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(6)
                            .background(Color.black.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }

                    // Inline Voice Playback Card
                    if msg.isVoiceMessage {
                        voiceBubbleContent
                    }

                    // Inline Image / Sticker / Video / File Preview Card
                    if msg.isImageMessage || msg.isStickerMessage {
                        imagePreviewContent
                    } else if msg.isVideoMessage || msg.isFileMessage {
                        filePreviewContent
                    }

                    HStack(alignment: .bottom, spacing: 6) {
                        Text(msg.text)
                            .font(.body)
                            .textSelection(.enabled)
                        HStack(spacing: 4) {
                            if let t = msg.time {
                                Text(t).font(.caption2).foregroundStyle(.secondary)
                            }
                            if msg.isSelf {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(MobileTheme.linkBlue)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(msg.isSelf ? MobileTheme.selfBubble : MobileTheme.otherBubble)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .shadow(color: .black.opacity(0.04), radius: 1, y: 1)
                .contextMenu {
                    Button { client.quotedMessage = msg } label: {
                        Label("Reply", systemImage: "arrowshape.turn.up.left")
                    }
                    Button { onForward() } label: {
                        Label("Forward", systemImage: "arrowshape.turn.up.right")
                    }
                    Button {
                        Task { await client.favoriteMessage(msg) }
                    } label: {
                        Label("Favorite", systemImage: "star")
                    }
                    if msg.isVoiceMessage {
                        Button {
                            Task { await client.transcribeVoice(message: msg) }
                        } label: {
                            Label("Transcribe Voice", systemImage: "waveform.and.magnifyingglass")
                        }
                    }
                    if msg.isMediaMessage || msg.isVoiceMessage {
                        Button {
                            Task { _ = await client.fetchAndCacheMedia(for: msg, chatName: chatName) }
                        } label: {
                            Label("Download Media", systemImage: "arrow.down.circle")
                        }
                    }
                    Button {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = msg.text
                        #elseif canImport(AppKit)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(msg.text, forType: .string)
                        #endif
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    if msg.isSelf {
                        Button(role: .destructive) {
                            Task { await client.recallMessage(msg) }
                        } label: {
                            Label("Recall", systemImage: "arrow.uturn.backward")
                        }
                    }
                    Button(role: .destructive) {
                        Task { await client.deleteMessage(msg) }
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
                if !msg.isSelf { Spacer(minLength: 56) }
            }
        }
    }

    private var voiceBubbleContent: some View {
        let isThisPlaying = audioPlayer.playingMessageId == msg.id && audioPlayer.isPlaying
        let isLoading = client.loadingMediaIds.contains(msg.id)
        return HStack(spacing: 10) {
            Button {
                if isThisPlaying {
                    audioPlayer.stop()
                } else if let url = client.cachedMediaURLs[msg.id] {
                    audioPlayer.togglePlay(url: url, messageId: msg.id)
                } else {
                    Task {
                        if let url = await client.fetchAndCacheMedia(for: msg, chatName: chatName) {
                            audioPlayer.play(url: url, messageId: msg.id)
                        }
                    }
                }
            } label: {
                if isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: isThisPlaying ? "stop.circle.fill" : "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(MobileTheme.green)
                }
            }
            Image(systemName: "waveform")
                .foregroundStyle(MobileTheme.green)
            if isThisPlaying && audioPlayer.duration > 0 {
                Text("\(Int(audioPlayer.currentTime))s / \(Int(audioPlayer.duration))s")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if let dur = msg.voice_duration_sec {
                Text("\(dur)s")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                Text("Voice")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var imagePreviewContent: some View {
        Group {
            if let img = client.cachedMediaImages[msg.id] {
                Image(platformImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: 220, maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .onTapGesture {
                        onOpenLightbox(img, client.cachedMediaURLs[msg.id])
                    }
            } else {
                Button {
                    Task {
                        if let url = await client.fetchAndCacheMedia(for: msg, chatName: chatName),
                           let img = client.cachedMediaImages[msg.id] {
                            onOpenLightbox(img, url)
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        if client.loadingMediaIds.contains(msg.id) {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "photo")
                        }
                        Text("Load Image Preview")
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Color.black.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    private var filePreviewContent: some View {
        Group {
            if let url = client.cachedMediaURLs[msg.id] {
                ShareLink(item: url) {
                    HStack(spacing: 8) {
                        Image(systemName: msg.isVideoMessage ? "film" : "doc.fill")
                            .foregroundStyle(MobileTheme.green)
                        Text(url.lastPathComponent)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Image(systemName: "square.and.arrow.up")
                            .font(.caption)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Color.black.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            } else {
                Button {
                    Task { _ = await client.fetchAndCacheMedia(for: msg, chatName: chatName) }
                } label: {
                    HStack(spacing: 8) {
                        if client.loadingMediaIds.contains(msg.id) {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: msg.isVideoMessage ? "film" : "doc.fill")
                        }
                        Text(msg.isVideoMessage ? "Download Video" : "Download File")
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Color.black.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }
}

// MARK: - Updates / Moments & Favorites Tab

public struct MobileMomentsView: View {
    @ObservedObject var client: MobileRelayClient
    @State private var segment: Int = 0 // 0 = Moments, 1 = Favorites
    @State private var showComposer = false
    @State private var postText = ""
    @State private var commentTarget: MobileMomentItem? = nil
    @State private var commentText = ""

    public var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $segment) {
                Text("Moments").tag(0)
                Text("Favorites").tag(1)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if segment == 0 {
                List(client.moments) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            MobileAvatarView(client: client, name: item.author, size: 38)
                            VStack(alignment: .leading) {
                                Text(item.author).font(.headline)
                                if let t = item.time {
                                    Text(t).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button {
                                Task {
                                    await client.interactMoment(
                                        action: "like",
                                        author: item.author,
                                        query: String(item.text.prefix(24))
                                    )
                                }
                            } label: {
                                Image(systemName: "heart").foregroundStyle(MobileTheme.green)
                            }
                            .buttonStyle(.borderless)

                            Button {
                                commentText = ""
                                commentTarget = item
                            } label: {
                                Image(systemName: "bubble.right").foregroundStyle(MobileTheme.green)
                            }
                            .buttonStyle(.borderless)
                        }
                        Text(item.text).font(.body)
                        if !item.likes.isEmpty {
                            Text("♡ \(item.likes.joined(separator: ", "))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !item.comments.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(item.comments) { c in
                                    HStack(alignment: .top, spacing: 4) {
                                        Text(c.author + ":").font(.caption.bold())
                                        Text(c.text).font(.caption)
                                    }
                                }
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(MobileTheme.subtleSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.plain)
                .refreshable { await client.loadMoments() }
                .task { await client.loadMoments() }
            } else {
                MobileFavoritesView(client: client)
            }
        }
        .navigationTitle(segment == 0 ? "Updates" : "Favorites")
        .toolbar {
            if segment == 0 {
                ToolbarItem(placement: .primaryAction) {
                    Button { showComposer = true } label: { Image(systemName: "camera.fill") }
                }
            }
        }
        .sheet(isPresented: $showComposer) {
            NavigationStack {
                Form {
                    TextEditor(text: $postText).frame(minHeight: 140)
                }
                .navigationTitle("New Update")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showComposer = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Post") {
                            let content = postText
                            postText = ""
                            showComposer = false
                            Task {
                                _ = await client.invoke(tool: "publish_moment", args: [
                                    "content": content,
                                    "publish": true
                                ])
                                await client.loadMoments()
                            }
                        }
                        .disabled(postText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .sheet(item: $commentTarget) { moment in
            NavigationStack {
                Form {
                    Section("Replying to \(moment.author)") {
                        Text(moment.text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    Section("Comment") {
                        TextField("Write a comment...", text: $commentText, axis: .vertical)
                            .lineLimit(1...4)
                    }
                }
                .navigationTitle("Comment on Moment")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { commentTarget = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Send") {
                            let text = commentText.trimmingCharacters(in: .whitespacesAndNewlines)
                            let target = moment
                            commentTarget = nil
                            guard !text.isEmpty else { return }
                            Task {
                                await client.interactMoment(
                                    action: "comment",
                                    author: target.author,
                                    query: String(target.text.prefix(24)),
                                    commentText: text
                                )
                            }
                        }
                        .disabled(commentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}

// MARK: - Contacts Tab (Friend Requests Accept/Ignore + Contact Star/Block)

public struct MobileContactsView: View {
    @ObservedObject var client: MobileRelayClient
    var selectedChatBinding: Binding<String?>? = nil
    @State private var query = ""
    @State private var showAdd = false
    @State private var wechatID = ""
    @State private var greeting = ""

    public var body: some View {
        List {
            if !client.friendRequests.isEmpty {
                Section("Friend Requests") {
                    ForEach(client.friendRequests) { req in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(req.name).font(.headline)
                                if let msg = req.message {
                                    Text(msg).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("Ignore") {
                                Task { await client.handleFriendRequest(name: req.name, action: "ignore") }
                            }
                            .buttonStyle(.bordered)
                            .tint(.secondary)

                            Button("Accept") {
                                Task { await client.handleFriendRequest(name: req.name, action: "accept") }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MobileTheme.green)
                        }
                    }
                }
            }

            Section("Contacts (\(client.contacts.count))") {
                ForEach(client.contacts) { contact in
                    Group {
                        if let binding = selectedChatBinding {
                            Button {
                                binding.wrappedValue = contact.name
                            } label: {
                                contactRow(contact)
                            }
                        } else {
                            NavigationLink(value: MobileChatSession(
                                name: contact.name, unread: false, unread_count: nil,
                                muted: false, pinned: false, mentioned_me: false,
                                has_draft: false, time: nil, preview: nil, is_active: false
                            )) {
                                contactRow(contact)
                            }
                        }
                    }
                    .swipeActions(edge: .leading) {
                        Button {
                            Task {
                                await client.manageContact(
                                    chatName: contact.name,
                                    action: contact.is_starred ? "unstar" : "star"
                                )
                            }
                        } label: {
                            Label(contact.is_starred ? "Unstar" : "Star", systemImage: contact.is_starred ? "star.slash" : "star.fill")
                        }
                        .tint(.yellow)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task {
                                await client.manageContact(chatName: contact.name, action: "block")
                            }
                        } label: {
                            Label("Block", systemImage: "hand.raised.fill")
                        }
                    }
                    .contextMenu {
                        Button {
                            Task {
                                await client.manageContact(
                                    chatName: contact.name,
                                    action: contact.is_starred ? "unstar" : "star"
                                )
                            }
                        } label: {
                            Label(contact.is_starred ? "Unstar Contact" : "Star Contact", systemImage: "star")
                        }
                        Button {
                            Task { await client.manageContact(chatName: contact.name, action: "unblock") }
                        } label: {
                            Label("Unblock Contact", systemImage: "checkmark.shield")
                        }
                        Button(role: .destructive) {
                            Task { await client.manageContact(chatName: contact.name, action: "block") }
                        } label: {
                            Label("Block Contact", systemImage: "hand.raised")
                        }
                    }
                }
            }
        }
        .searchable(text: $query, prompt: "Search contacts...")
        .onSubmit(of: .search) { Task { await client.loadContacts(query: query) } }
        .navigationTitle("Contacts")
        .navigationDestination(for: MobileChatSession.self) { chat in
            MobileChatDetailView(client: client, chatName: chat.name)
        }
        .task {
            await client.loadContacts()
            await client.loadFriendRequests()
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showAdd = true } label: { Image(systemName: "person.badge.plus") }
            }
        }
        .sheet(isPresented: $showAdd) {
            NavigationStack {
                Form {
                    TextField("WeChat ID / Phone", text: $wechatID)
                    TextField("Greeting (optional)", text: $greeting)
                }
                .navigationTitle("Add Contact")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showAdd = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Send") {
                            let id = wechatID
                            let gr = greeting
                            showAdd = false
                            wechatID = ""
                            greeting = ""
                            Task {
                                _ = await client.invoke(tool: "add_contact_by_wechat_id", args: [
                                    "wechat_id": id,
                                    "greeting": gr,
                                    "confirm": true
                                ])
                            }
                        }
                        .disabled(wechatID.isEmpty)
                    }
                }
            }
        }
    }

    private func contactRow(_ contact: MobileContactEntry) -> some View {
        HStack(spacing: 12) {
            MobileAvatarView(client: client, name: contact.name, size: 38)
            VStack(alignment: .leading) {
                HStack(spacing: 4) {
                    Text(contact.name).font(.body.weight(.medium)).foregroundStyle(.primary)
                    if contact.is_starred {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                    }
                }
                if let wid = contact.wechat_id {
                    Text(wid).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Global Search Tab

public struct MobileSearchView: View {
    @ObservedObject var client: MobileRelayClient
    var selectedChatBinding: Binding<String?>? = nil
    @State private var query = ""
    @State private var liveSearch = false

    public var body: some View {
        VStack(spacing: 0) {
            Picker("Mode", selection: $liveSearch) {
                Text("Instant Cache").tag(false)
                Text("Live Host").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16).padding(.vertical, 8)

            List(client.searchHits) { hit in
                Group {
                    if let binding = selectedChatBinding {
                        Button {
                            binding.wrappedValue = hit.chat_name
                        } label: {
                            hitRow(hit)
                        }
                    } else {
                        NavigationLink(value: MobileChatSession(
                            name: hit.chat_name, unread: false, unread_count: nil,
                            muted: false, pinned: false, mentioned_me: false,
                            has_draft: false, time: hit.time, preview: hit.text, is_active: false
                        )) {
                            hitRow(hit)
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
        .searchable(text: $query, prompt: "Search all messages...")
        .onSubmit(of: .search) {
            Task { await client.searchMessages(query: query, live: liveSearch) }
        }
        .navigationTitle("Search")
        .navigationDestination(for: MobileChatSession.self) { chat in
            MobileChatDetailView(client: client, chatName: chat.name)
        }
    }

    private func hitRow(_ hit: MobileSearchHit) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(hit.chat_name).font(.headline).foregroundStyle(.primary)
                Spacer()
                if let t = hit.time { Text(t).font(.caption).foregroundStyle(.secondary) }
            }
            Text(hit.text).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
        }
    }
}

// MARK: - Settings Tab (Multi-Account Relay + Cache Stats + FaceID/TouchID Lock + Remote QR)

public struct MobileSettingsView: View {
    @ObservedObject var manager: RelayAccountManager
    @ObservedObject var client: MobileRelayClient
    @ObservedObject var lockManager: MobileAppLockManager
    @State private var showAddAccount = false
    @State private var editingAccount: RelayAccount? = nil
    @State private var showQRSheet = false
    @State private var probeText: String? = nil

    public var body: some View {
        Form {
            Section("Active Relay Status") {
                HStack {
                    Circle()
                        .fill(client.isConnected ? MobileTheme.green : MobileTheme.badgeRed)
                        .frame(width: 10, height: 10)
                    Text(client.statusMessage)
                    Spacer()
                    if let ms = client.latencyMs {
                        Text("\(ms) ms").font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Protocol", value: "v\(client.protocolVersion) · Seq #\(client.lastEventSeq)")
                HStack {
                    Button("Test Connection") {
                        Task {
                            let (_, msg) = await client.testConnection()
                            probeText = msg
                        }
                    }
                    Spacer()
                    Button("Reconnect") { client.connect(resetSeq: false) }
                }
                if let p = probeText {
                    Text(p).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }

            Section("SQLite Cache Stats") {
                if let stats = client.cacheStats {
                    LabeledContent("Cached Chats", value: "\(stats.total_chats)")
                    LabeledContent("Cached Messages", value: "\(stats.total_messages)")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Database Path").font(.caption).foregroundStyle(.secondary)
                        Text(stats.db_path).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                    }
                } else {
                    Text("No cache stats loaded yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button {
                    Task { await client.loadCacheStats() }
                } label: {
                    Label("Refresh Cache Stats", systemImage: "arrow.clockwise")
                }
            }

            Section("Security") {
                Toggle(isOn: $lockManager.isLockEnabled) {
                    Label("Lock with \(lockManager.biometryLabel)", systemImage: lockManager.biometryIcon)
                }
            }

            Section("Relay Accounts (\(manager.accounts.count))") {
                ForEach(manager.accounts) { acc in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(acc.name).font(.body.weight(.medium))
                            Text(acc.relayURL).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if manager.activeAccountId == acc.id {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(MobileTheme.green)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { manager.activeAccountId = acc.id }
                    .swipeActions {
                        Button("Edit") { editingAccount = acc }.tint(.blue)
                        Button("Delete", role: .destructive) { manager.deleteAccount(acc) }
                    }
                }
                Button { showAddAccount = true } label: {
                    Label("Add Remote Relay Account", systemImage: "plus.circle.fill")
                }
            }

            Section("Remote Host Control") {
                Button {
                    showQRSheet = true
                    Task { await client.fetchLoginQR() }
                } label: {
                    Label("Remote Login QR Code", systemImage: "qrcode")
                }
                NavigationLink {
                    MobileFavoritesView(client: client)
                } label: {
                    Label("Saved Favorites", systemImage: "star.square.on.square")
                }
            }
        }
        .navigationTitle("Settings")
        .task {
            await client.loadCacheStats()
        }
        .sheet(isPresented: $showAddAccount) {
            AddEditRelayAccountSheet(manager: manager, existing: nil)
        }
        .sheet(item: $editingAccount) { acc in
            AddEditRelayAccountSheet(manager: manager, existing: acc)
        }
        .sheet(isPresented: $showQRSheet) {
            NavigationStack {
                VStack(spacing: 16) {
                    if let state = client.loginState {
                        Text("Host State: \(state)").font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let img = client.loginQRImage {
                        Image(platformImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 320, maxHeight: 360)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        ProgressView("Capturing host QR window...")
                    }
                    Button("Refresh QR") { Task { await client.fetchLoginQR() } }
                        .buttonStyle(.borderedProminent)
                        .tint(MobileTheme.green)
                }
                .padding()
                .navigationTitle("Remote Login QR")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { showQRSheet = false } }
                }
            }
        }
    }
}
