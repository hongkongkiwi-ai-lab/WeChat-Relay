import SwiftUI
import PhotosUI
import AVFoundation

// MARK: - Root Adaptive Navigation (WhatsApp / WeChat iOS & iPadOS)

public struct MobileRootView: View {
    @ObservedObject var manager: RelayAccountManager
    @State private var selectedTab: Int = 2 // Chats default (like WhatsApp)
    @State private var showAccountSwitcher = false

    public init(manager: RelayAccountManager) {
        self.manager = manager
    }

    public var body: some View {
        let client = manager.activeClient
        TabView(selection: $selectedTab) {
            NavigationStack {
                MobileMomentsView(client: client)
            }
            .tabItem {
                Label("Updates", systemImage: "circle.dashed.inset.filled")
            }
            .tag(0)

            NavigationStack {
                MobileContactsView(client: client)
            }
            .tabItem {
                Label("Contacts", systemImage: "person.2.fill")
            }
            .badge(client.friendRequests.count)
            .tag(1)

            NavigationStack {
                MobileChatsListView(
                    manager: manager,
                    client: client,
                    showAccountSwitcher: $showAccountSwitcher
                )
            }
            .tabItem {
                Label("Chats", systemImage: "message.fill")
            }
            .badge(Int(manager.totalUnreadAcrossAllAccounts))
            .tag(2)

            NavigationStack {
                MobileSearchView(client: client)
            }
            .tabItem {
                Label("Search", systemImage: "magnifyingglass")
            }
            .tag(3)

            NavigationStack {
                MobileSettingsView(manager: manager, client: client)
            }
            .tabItem {
                Label("Settings", systemImage: "gearshape.fill")
            }
            .tag(4)
        }
        .tint(MobileTheme.green)
        .sheet(isPresented: $showAccountSwitcher) {
            AccountSwitcherSheet(manager: manager)
        }
        .onOpenURL { url in
            _ = manager.handleDeepLink(url)
        }
    }
}

// MARK: - Account Switcher Pill & Sheet (Multi-Account / Multi-Relay)

struct AccountSwitcherSheet: View {
    @ObservedObject var manager: RelayAccountManager
    @Environment(\.dismiss) private var dismiss
    @State private var showAddAccount = false

    var body: some View {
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
                                        Text(acc.name)
                                            .font(.headline)
                                            .foregroundStyle(.primary)
                                        Text(acc.serviceLabel)
                                            .font(.caption2)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(MobileTheme.green.opacity(0.14))
                                            .foregroundStyle(MobileTheme.green)
                                            .clipShape(Capsule())
                                    }
                                    Text(acc.relayURL)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if let unread = c?.totalUnread, unread > 0 {
                                    Text("\(unread)")
                                        .font(.caption.bold())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(MobileTheme.green)
                                        .clipShape(Capsule())
                                }
                                if isActive {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(MobileTheme.green)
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
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showAddAccount = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showAddAccount) {
                AddEditRelayAccountSheet(manager: manager, existing: nil)
            }
        }
    }
}

struct AddEditRelayAccountSheet: View {
    @ObservedObject var manager: RelayAccountManager
    let existing: RelayAccount?
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var serviceLabel: String = "WhatsApp / WeChat Relay"
    @State private var relayURL: String = "https://"
    @State private var token: String = ""
    @State private var tlsPin: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Account Identity") {
                    TextField("Account Name (e.g. HK Personal Mac)", text: $name)
                    TextField("Label (e.g. WhatsApp Relay, WeChat Work)", text: $serviceLabel)
                }
                Section("Remote Relay Endpoint (VPN-less HTTPS/WSS)") {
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
                    Text("Tip: Run `wechat-relay --tls --token ...` or `scripts/start-tunnel.sh` on your overseas Mac. Connects over standard HTTPS port 443 without needing a VPN.")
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
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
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

struct MobileChatsListView: View {
    @ObservedObject var manager: RelayAccountManager
    @ObservedObject var client: MobileRelayClient
    @Binding var showAccountSwitcher: Bool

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

    var body: some View {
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
                                Button("PID \(inst.pid) — \(inst.active_chat ?? inst.title)") {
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
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(MobileTheme.subtleSurface)
                            .clipShape(Capsule())
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }

            List(filteredChats) { chat in
                NavigationLink(value: chat) {
                    MobileChatRow(client: client, chat: chat)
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
                    }
                    .tint(MobileTheme.linkBlue)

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
                    }
                    .tint(.gray)
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        Task {
                            _ = await client.invoke(tool: "manage_chat_session", args: [
                                "chat_name": chat.name,
                                "action": "hide"
                            ])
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
                    }
                    .tint(.orange)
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
                        Image(systemName: "chevron.down")
                            .font(.caption2)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(MobileTheme.subtleSurface)
                    .clipShape(Capsule())
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showNewGroup = true
                } label: {
                    Image(systemName: "square.and.pencil")
                }
            }
        }
        .sheet(isPresented: $showNewGroup) {
            NavigationStack {
                Form {
                    TextField("Group Name (optional)", text: $newGroupName)
                    TextField("Members (comma-separated)", text: $newGroupMembers)
                }
                .navigationTitle("New Group")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showNewGroup = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Create") {
                            let members = newGroupMembers.split(separator: ",")
                                .map { $0.trimmingCharacters(in: .whitespaces) }
                                .filter { !$0.isEmpty }
                            Task {
                                var args: [String: Any] = ["members": members, "confirm": true]
                                if !newGroupName.isEmpty { args["group_name"] = newGroupName }
                                _ = await client.invoke(tool: "create_group_chat", args: args)
                                showNewGroup = false
                                await client.refreshChats()
                            }
                        }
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
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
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
            Color(red: 0.28, green: 0.68, blue: 0.42)
        ]
        var h = 0
        for u in name.unicodeScalars { h = (h &* 31) &+ Int(u.value) }
        return palette[abs(h) % palette.count]
    }

    var body: some View {
        Group {
            if let img = client.cachedAvatars[name] {
                Image(platformImage: img)
                    .resizable()
                    .scaledToFill()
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
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if chat.muted {
                        Image(systemName: "bell.slash.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if chat.unread {
                        let cnt = chat.unread_count ?? 1
                        Text(cnt > 99 ? "99+" : "\(cnt)")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(chat.muted ? Color.gray : MobileTheme.green)
                            .clipShape(Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - WhatsApp-Style Chat Detail View

struct MobileChatDetailView: View {
    @ObservedObject var client: MobileRelayClient
    let chatName: String

    @State private var draftText: String = ""
    @State private var selectedPhotoItem: PhotosPickerItem? = nil
    @State private var showForwardAlert = false
    @State private var forwardTarget = ""
    @State private var messageToForward: MobileChatMessage? = nil

    var body: some View {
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
                            MobileMessageBubble(client: client, msg: msg, onForward: {
                                messageToForward = msg
                                showForwardAlert = true
                            })
                            .id(msg.id)
                        }

                        ForEach(client.pendingMessages.filter { $0.chatName == chatName }) { pending in
                            HStack {
                                Spacer(minLength: 60)
                                VStack(alignment: .trailing, spacing: 3) {
                                    Text(pending.text)
                                        .font(.body)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(MobileTheme.selfBubble.opacity(0.85))
                                        .clipShape(RoundedRectangle(cornerRadius: 16))
                                    HStack(spacing: 4) {
                                        switch pending.state {
                                        case .sending:
                                            ProgressView().scaleEffect(0.6)
                                            Text("Sending...").font(.caption2).foregroundStyle(.secondary)
                                        case .sent:
                                            Image(systemName: "checkmark").font(.caption2).foregroundStyle(.secondary)
                                        case .failed(let err):
                                            Text(err).font(.caption2).foregroundStyle(MobileTheme.badgeRed)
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
                        Text(q.text)
                            .font(.caption)
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { client.quotedMessage = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(MobileTheme.surface)
            }

            // WhatsApp-style Composer Bar
            HStack(spacing: 10) {
                PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                    Image(systemName: "plus")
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

                TextField("Message", text: $draftText, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(MobileTheme.subtleSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .onChange(of: draftText) { _, val in
                        client.setDraft(val, for: chatName)
                    }

                Button {
                    let txt = draftText
                    draftText = ""
                    Task { await client.sendMessage(text: txt) }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .gray : MobileTheme.green)
                }
                .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(MobileTheme.surface)
        }
        .navigationTitle(chatName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            draftText = client.draft(for: chatName)
            await client.selectChat(chatName)
        }
        .alert("Forward Message", isPresented: $showForwardAlert) {
            TextField("Target chat name", text: $forwardTarget)
            Button("Cancel", role: .cancel) {}
            Button("Send") {
                guard let m = messageToForward, !forwardTarget.isEmpty else { return }
                let target = forwardTarget
                forwardTarget = ""
                Task {
                    _ = await client.invoke(tool: "forward_message_by_chat", args: [
                        "from_chat_name": chatName,
                        "to_chat_name": [target],
                        "query": String(m.text.prefix(40)),
                        "confirm_forward": true
                    ])
                }
            }
        }
    }
}

struct MobileMessageBubble: View {
    @ObservedObject var client: MobileRelayClient
    let msg: MobileChatMessage
    let onForward: () -> Void

    var body: some View {
        if msg.isSystem {
            Text(msg.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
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
                    HStack(alignment: .bottom, spacing: 6) {
                        if msg.isVoiceMessage {
                            Image(systemName: "waveform")
                                .foregroundStyle(MobileTheme.green)
                        }
                        Text(msg.text)
                            .font(.body)
                            .textSelection(.enabled)
                    }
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
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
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
                            Task {
                                _ = await client.invoke(tool: "recall_message", args: [
                                    "chat_name": client.activeChat ?? "",
                                    "query": String(msg.text.prefix(40)),
                                    "confirm": true
                                ])
                                if let active = client.activeChat {
                                    await client.loadMessages(chatName: active, reset: true)
                                }
                            }
                        } label: {
                            Label("Recall", systemImage: "arrow.uturn.backward")
                        }
                    }
                }
                if !msg.isSelf { Spacer(minLength: 56) }
            }
        }
    }
}

// MARK: - Updates / Moments Tab

struct MobileMomentsView: View {
    @ObservedObject var client: MobileRelayClient
    @State private var showComposer = false
    @State private var postText = ""

    var body: some View {
        List(client.moments) { item in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    MobileAvatarView(client: client, name: item.author, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.author).font(.headline)
                        if let t = item.time {
                            Text(t).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button {
                        Task {
                            _ = await client.invoke(tool: "interact_moment", args: [
                                "action": "like",
                                "author": item.author,
                                "query": String(item.text.prefix(24)),
                                "confirm": true
                            ])
                            await client.loadMoments()
                        }
                    } label: {
                        Image(systemName: "heart")
                            .foregroundStyle(MobileTheme.green)
                    }
                }
                Text(item.text).font(.body)
                if !item.likes.isEmpty {
                    Text("♡ \(item.likes.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(MobileTheme.linkBlue)
                }
            }
            .padding(.vertical, 4)
        }
        .listStyle(.plain)
        .refreshable { await client.loadMoments() }
        .task { await client.loadMoments() }
        .navigationTitle("Updates")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showComposer = true } label: { Image(systemName: "camera.fill") }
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
    }
}

// MARK: - Contacts Tab

struct MobileContactsView: View {
    @ObservedObject var client: MobileRelayClient
    @State private var query = ""
    @State private var showAdd = false
    @State private var wechatId = ""
    @State private var greeting = ""

    var body: some View {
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
                            Button("Accept") {
                                Task {
                                    _ = await client.invoke(tool: "handle_friend_request", args: [
                                        "name": req.name,
                                        "action": "accept",
                                        "confirm": true
                                    ])
                                    await client.loadFriendRequests()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MobileTheme.green)
                        }
                    }
                }
            }
            Section("Contacts (\(client.contacts.count))") {
                ForEach(client.contacts) { contact in
                    NavigationLink(value: MobileChatSession(
                        name: contact.name, unread: false, unread_count: nil,
                        muted: false, pinned: false, mentioned_me: false,
                        has_draft: false, time: nil, preview: nil, is_active: false
                    )) {
                        HStack(spacing: 12) {
                            MobileAvatarView(client: client, name: contact.name, size: 38)
                            VStack(alignment: .leading) {
                                Text(contact.name).font(.body.weight(.medium))
                                if let wid = contact.wechat_id {
                                    Text(wid).font(.caption).foregroundStyle(.secondary)
                                }
                            }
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
                    TextField("WeChat ID / Phone", text: $wechatId)
                    TextField("Greeting (optional)", text: $greeting)
                }
                .navigationTitle("Add Contact")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showAdd = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Send") {
                            Task {
                                _ = await client.invoke(tool: "add_contact_by_wechat_id", args: [
                                    "wechat_id": wechatId,
                                    "greeting": greeting,
                                    "confirm": true
                                ])
                                showAdd = false
                            }
                        }
                        .disabled(wechatId.isEmpty)
                    }
                }
            }
        }
    }
}

// MARK: - Global Search Tab

struct MobileSearchView: View {
    @ObservedObject var client: MobileRelayClient
    @State private var query = ""
    @State private var liveSearch = false

    var body: some View {
        VStack(spacing: 0) {
            Picker("Mode", selection: $liveSearch) {
                Text("Instant Cache").tag(false)
                Text("Live Host").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            List(client.searchHits) { hit in
                NavigationLink(value: MobileChatSession(
                    name: hit.chat_name, unread: false, unread_count: nil,
                    muted: false, pinned: false, mentioned_me: false,
                    has_draft: false, time: hit.time, preview: hit.text, is_active: false
                )) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(hit.chat_name).font(.headline)
                            Spacer()
                            if let t = hit.time { Text(t).font(.caption).foregroundStyle(.secondary) }
                        }
                        Text(hit.text).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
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
}

// MARK: - Settings Tab (Multi-Account Relay + Remote QR + Diagnostics)

struct MobileSettingsView: View {
    @ObservedObject var manager: RelayAccountManager
    @ObservedObject var client: MobileRelayClient

    @State private var showAddAccount = false
    @State private var editingAccount: RelayAccount? = nil
    @State private var showQRSheet = false
    @State private var probeText: String? = nil

    var body: some View {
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
                Button {
                    showAddAccount = true
                } label: {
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
            }
        }
        .navigationTitle("Settings")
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
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showQRSheet = false }
                    }
                }
            }
        }
    }
}
