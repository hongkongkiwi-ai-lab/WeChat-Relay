import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Official macOS WeChat 4.x Chat List Sidebar

struct ChatListSidebar: View {
    @ObservedObject var client: WeChatRelayClient
    @Binding var searchText: String
    let compactRows: Bool
    @FocusState private var searching: Bool
    @State private var unreadOnly = false
    @State private var deletingChat: String?
    @State private var showCreateGroupSheet = false
    @State private var showAddContactSheet = false

    private var sortedChats: [ChatSession] {
        let filtered = client.chats.filter { c in
            if unreadOnly && !c.unread { return false }
            if searchText.isEmpty { return true }
            let q = searchText.lowercased()
            return c.name.lowercased().contains(q)
                || (c.preview?.lowercased().contains(q) ?? false)
        }
        // Keep pinned chats at the top just like official WeChat
        let pinned = filtered.filter(\.pinned)
        let regular = filtered.filter { !$0.pinned }
        return pinned + regular
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 14))
                        .accessibilityHidden(true)
                    TextField("Search", text: $searchText)
                        .textFieldStyle(.plain)
                        .wechatFont(14)
                        .focused($searching)
                        .accessibilityLabel("Search chats")
                        .onExitCommand { searchText = ""; searching = false }
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .frame(width: 24, height: 24)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear chat search")
                    }
                }
                .padding(.horizontal, 8)
                .frame(minHeight: 32)
                .background(WeChatTheme.searchFieldBackground, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(searching ? Color.accentColor : .clear, lineWidth: 2))

                // Official "+" button for New Group Chat / Add Contacts / Filter Unread
                Menu {
                    Button {
                        showCreateGroupSheet = true
                    } label: {
                        Label("New Group Chat", systemImage: "person.2.badge.plus")
                    }
                    Button {
                        showAddContactSheet = true
                    } label: {
                        Label("Add Contacts", systemImage: "person.badge.plus")
                    }
                    Divider()
                    Button {
                        unreadOnly.toggle()
                        Task { await client.refreshChats(unreadOnly: unreadOnly) }
                    } label: {
                        Label(
                            unreadOnly ? "Show All Chats" : "Filter Unread Only",
                            systemImage: unreadOnly ? "checkmark.circle.fill" : "envelope.badge"
                        )
                    }
                    Button {
                        Task { await client.refreshChats(unreadOnly: unreadOnly) }
                    } label: {
                        Label("Refresh Chats", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 19))
                        .frame(width: 30, height: 32)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Chat actions")
                .help("New group, add contacts, filter or refresh chats")
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 52)
            .background(WeChatTheme.sidebarBackground)

            Rectangle()
                .fill(WeChatTheme.divider)
                .frame(height: 1)

            // Unread filter banner when active
            if unreadOnly {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(WeChatTheme.actionText)
                    Text("Unread Chats Only")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear") {
                        unreadOnly = false
                        Task { await client.refreshChats(unreadOnly: false) }
                    }
                    .font(.system(size: 11))
                    .buttonStyle(.borderless)
                    .foregroundStyle(WeChatTheme.actionText)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(WeChatTheme.pinnedRow)
            }

            List(sortedChats, selection: Binding<String?>(
                get: { client.activeChat },
                set: { name in
                    guard let name, name != client.activeChat else { return }
                    Task { await client.selectChat(name) }
                }
            )) { chat in
                ChatRowView(chat: chat, isSelected: client.activeChat == chat.name, compact: compactRows)
                    .tag(chat.id)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .contextMenu {
                        Button(chat.pinned ? "Unpin" : "Sticky on Top") {
                            Task {
                                await client.manageChatSession(
                                    chatName: chat.name,
                                    action: chat.pinned ? "unpin" : "pin"
                                )
                            }
                        }
                        Button(chat.muted ? "Unmute Notifications" : "Mute Notifications") {
                            Task {
                                await client.manageChatSession(
                                    chatName: chat.name,
                                    action: chat.muted ? "unmute" : "mute"
                                )
                            }
                        }
                        Button(chat.unread ? "Mark as Read" : "Mark as Unread") {
                            Task {
                                await client.manageChatSession(
                                    chatName: chat.name,
                                    action: chat.unread ? "mark_read" : "mark_unread"
                                )
                            }
                        }
                        Divider()
                        Button("Hide Chat") {
                            Task { await client.manageChatSession(chatName: chat.name, action: "hide") }
                        }
                        Button("Delete Chat", role: .destructive) {
                            deletingChat = chat.name
                        }
                    }
            }
            .listStyle(.plain)
            .contentMargins(.horizontal, 0, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .accessibilityLabel("Chats")
            .overlay {
                if sortedChats.isEmpty {
                    Text(searchText.isEmpty ? (unreadOnly ? "No unread chats" : "No chats loaded") : "No matching chats")
                        .wechatFont(14)
                        .foregroundStyle(WeChatTheme.metadata)
                        .multilineTextAlignment(.center)
                        .padding()
                }
            }
            .background(WeChatTheme.sidebarBackground)
        }
        .background(WeChatTheme.sidebarBackground)
        .confirmationDialog("Delete chat?", isPresented: Binding(
            get: { deletingChat != nil }, set: { if !$0 { deletingChat = nil } }
        ), presenting: deletingChat) { name in
            Button("Delete chat with \(name)", role: .destructive) {
                Task { await client.manageChatSession(chatName: name, action: "delete") }
            }
        }
        .sheet(isPresented: $showCreateGroupSheet) {
            QuickContactSheet(client: client, action: .group)
        }
        .sheet(isPresented: $showAddContactSheet) {
            QuickContactSheet(client: client, action: .add)
        }
    }
}

struct ChatRowView: View {
    let chat: ChatSession
    let isSelected: Bool
    let compact: Bool

    @Environment(\.wechatFontScale) private var scale

    private var rowBackground: Color {
        if isSelected { return WeChatTheme.chatSelection }
        if chat.pinned { return WeChatTheme.pinnedRow }
        return WeChatTheme.sidebarBackground
    }

    var body: some View {
        HStack(spacing: compact ? 6 : 11) {
            ZStack(alignment: .topTrailing) {
                WeChatAvatar(name: chat.name, size: compact ? 30 : min(50, max(40, 44 * scale)), cornerRadius: 7)
                if chat.unread {
                    if chat.muted {
                        Circle()
                            .fill(WeChatTheme.badgeRed)
                            .frame(width: 9, height: 9)
                            .offset(x: 3.5, y: -3.5)
                    } else {
                        let count = chat.unread_count ?? 1
                        Text(count > 99 ? "99+" : "\(count)")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, count > 9 ? 4.5 : 0)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(WeChatTheme.badgeRed)
                            .clipShape(Capsule())
                            .offset(x: 6, y: -5)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(chat.name)
                        .wechatFont(16, weight: .medium)
                        .lineLimit(compact ? 2 : 1)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                    if !compact, let time = chat.time, !time.isEmpty {
                        ViewThatFits(in: .horizontal) {
                            Text(time).wechatFont(12).fixedSize()
                            Color.clear.frame(width: 0, height: 0)
                        }
                        .foregroundStyle(isSelected ? .white : WeChatTheme.metadata)
                    }
                }

                HStack(spacing: 4) {
                    if chat.mentioned_me { Image(systemName: "at") }
                    if chat.has_draft { Image(systemName: "pencil") }
                    Text(chat.preview ?? "")
                        .wechatFont(14)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if chat.pinned { Image(systemName: "pin.fill") }
                    if chat.muted { Image(systemName: "bell.slash") }
                }
                .font(.system(size: 12))
                .foregroundStyle(isSelected ? .white : WeChatTheme.metadata)
            }
        }
        .foregroundStyle(isSelected ? Color.white : Color.primary)
        .padding(.horizontal, compact ? 6 : 12)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackground)
        .listRowBackground(rowBackground)
        .overlay(alignment: .leading) {
            if isSelected { Capsule().fill(.white).frame(width: 3, height: 26) }
        }
        .overlay(alignment: .bottom) {
            Divider().padding(.leading, compact ? 42 : 68)
        }
        .contentShape(Rectangle())
        .help([chat.name, chat.time, chat.preview].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(chat.name)
        .accessibilityValue([
            chat.unread ? "\(chat.unread_count ?? 1) unread" : nil,
            chat.pinned ? "Pinned" : nil,
            chat.muted ? "Muted" : nil,
            chat.mentioned_me ? "Mentioned you" : nil,
            chat.has_draft ? "Draft" : nil,
            chat.time, chat.preview
        ].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Official macOS WeChat 4.x Chat Detail View

struct ChatDetailView: View {
    @ObservedObject var client: WeChatRelayClient
    @StateObject private var recorder = VoiceRecorder()
    @StateObject private var audioPlayer = AudioPlaybackController.shared
    @Environment(\.wechatFontScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var composing: Bool
    @State private var draftText = ""
    @State private var showStickerPopover = false
    @State private var showInfoDrawer = false
    @State private var showChatHistoryPopover = false
    @State private var forwardTargetMessages: [ChatMessage] = []
    @State private var showForwardSheet = false
    @State private var confirmingDeletion = false
    @State private var deletingMessage: ChatMessage?
    @State private var forwardSearch = ""
    @State private var forwardSelectedChats: Set<String> = []
    @State private var forwardManualInput = ""
    @State private var lightboxImage: NSImage? = nil
    @State private var isDropTargeted = false

    /// Active `@query` token at the end of `draftText` for interactive @mention autocomplete
    private var activeMentionQuery: String? {
        guard let atIdx = draftText.lastIndex(of: "@") else { return nil }
        if atIdx > draftText.startIndex {
            let prev = draftText[draftText.index(before: atIdx)]
            if !prev.isWhitespace && !prev.isNewline { return nil }
        }
        let after = String(draftText[draftText.index(after: atIdx)...])
        if after.contains(" ") || after.contains("\n") { return nil }
        return after
    }

    private var mentionCandidates: [String] {
        guard let q = activeMentionQuery?.lowercased() else { return [] }
        var pool: [String] = ["All"]
        var seen: Set<String> = ["all"]
        for m in client.messages {
            if let s = m.sender_name, !s.isEmpty, s != "Me", seen.insert(s.lowercased()).inserted {
                pool.append(s)
            }
        }
        for c in client.contacts {
            if seen.insert(c.name.lowercased()).inserted {
                pool.append(c.name)
            }
        }
        if q.isEmpty { return Array(pool.prefix(8)) }
        return Array(pool.filter { $0.lowercased().contains(q) }.prefix(8))
    }

    private func insertMention(_ name: String) {
        guard let atIdx = draftText.lastIndex(of: "@") else { return }
        draftText = String(draftText[..<atIdx]) + "@\(name) "
    }

    private var forwardCandidateNames: [String] {
        var names: [String] = []
        var seen: Set<String> = []
        for c in client.chats where seen.insert(c.name).inserted {
            names.append(c.name)
        }
        for c in client.contacts where seen.insert(c.name).inserted {
            names.append(c.name)
        }
        let q = forwardSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return names }
        return names.filter { $0.lowercased().contains(q) }
    }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                if let chatName = client.activeChat {
                    HStack(spacing: 8) {
                        Text(chatName)
                            .wechatFont(17, weight: .semibold)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .help(chatName)
                            .accessibilityAddTraits(.isHeader)
                        if client.isLoadingMessages {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("Loading messages")
                        }
                        Spacer()
                        Button {
                            client.isMultiSelectMode.toggle()
                            if !client.isMultiSelectMode { client.selectedMessageIds.removeAll() }
                        } label: {
                            Image(systemName: client.isMultiSelectMode ? "checkmark.circle.fill" : "checklist")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(client.isMultiSelectMode ? WeChatTheme.green : .primary.opacity(0.65))
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(client.isMultiSelectMode ? "Exit selection" : "Select messages")
                        .accessibilityAddTraits(client.isMultiSelectMode ? .isSelected : [])
                        .help(client.isMultiSelectMode ? "Exit Multi-Select" : "Select Messages")

                        Button {
                            showInfoDrawer.toggle()
                            if showInfoDrawer {
                                Task { await client.loadChatInfo() }
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.7))
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Chat info")
                        .help("Chat Info")
                        .popover(isPresented: $showInfoDrawer) {
                            ChatInfoDrawerView(client: client, isPresented: $showInfoDrawer)
                                .frame(width: 320, height: min(580, proxy.size.height))
                        }
                    }
                    .padding(.horizontal, 20)
                    .frame(minHeight: 52)
                    .background(WeChatTheme.headerBackground)

                    WeChatTheme.divider.frame(height: 1)

                    // Message Canvas
                    messageCanvasView(chatName: chatName)
                        .overlay {
                            if isDropTargeted {
                                Rectangle().strokeBorder(WeChatTheme.green, lineWidth: 2.5)
                                    .allowsHitTesting(false)
                            }
                        }
                        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                            handleDroppedFiles(providers)
                        }

                    // Quoted Reply Preview Banner
                    if let q = client.quotedMessage {
                        HStack(spacing: 8) {
                            Rectangle()
                                .fill(WeChatTheme.green)
                                .frame(width: 2.5, height: 18)
                                .cornerRadius(1.5)
                            Text("\(q.sender_name ?? (q.sender == "SELF" ? "Me" : chatName)): \(q.text)")
                                .wechatFont(12)
                                .lineLimit(1)
                                .help(q.text)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                client.quotedMessage = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 15))
                                    .frame(width: 26, height: 26)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Cancel reply")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .background(WeChatTheme.headerBackground)
                    }

                    // Multi-Select Batch Action Bar
                    if client.isMultiSelectMode {
                        HStack(spacing: 8) {
                            Text("\(client.selectedMessageIds.count) selected")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                let chosen = client.messages.filter { client.selectedMessageIds.contains($0.id) }
                                guard !chosen.isEmpty else { return }
                                forwardTargetMessages = chosen
                                forwardSelectedChats = []
                                forwardSearch = ""
                                forwardManualInput = ""
                                showForwardSheet = true
                            } label: {
                                Label("Forward", systemImage: "arrowshape.turn.up.right")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(WeChatTheme.chatSelection)
                            .controlSize(.small)
                            .disabled(client.selectedMessageIds.isEmpty)

                            Button(role: .destructive) {
                                confirmingDeletion = true
                            } label: {
                                Label("Delete", systemImage: "trash")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(client.selectedMessageIds.isEmpty)

                            Button("Cancel") {
                                client.selectedMessageIds.removeAll()
                                client.isMultiSelectMode = false
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 12))
                        }
                        .confirmationDialog("Delete selected messages?", isPresented: $confirmingDeletion) {
                            Button("Delete \(client.selectedMessageIds.count) Messages", role: .destructive) {
                                let chosen = client.messages.filter { client.selectedMessageIds.contains($0.id) }
                                Task {
                                    for m in chosen {
                                        await client.deleteMessage(m)
                                    }
                                    client.selectedMessageIds.removeAll()
                                    client.isMultiSelectMode = false
                                }
                            }
                        }
                        .padding(10)
                        .background(WeChatTheme.subtleSurface)
                    } else {
                        composerWithMentions(chatName: chatName, size: proxy.size)
                    }
                } else {
                    emptyWorkspace
                }
            }
        }
        .onExitCommand {
            if client.isMultiSelectMode {
                client.isMultiSelectMode = false
                client.selectedMessageIds.removeAll()
            } else {
                client.quotedMessage = nil
            }
        }
        .onAppear { draftText = client.activeChat.map { client.draft(for: $0) } ?? "" }
        .onChange(of: client.activeChat) { oldChat, newChat in
            showInfoDrawer = false
            deletingMessage = nil
            confirmingDeletion = false
            showChatHistoryPopover = false
            client.isMultiSelectMode = false
            client.selectedMessageIds.removeAll()
            if let oldChat {
                client.setDraft(draftText, for: oldChat)
            }
            draftText = newChat.map { client.draft(for: $0) } ?? ""
        }
        .onChange(of: draftText) { _, newValue in
            if let active = client.activeChat {
                client.setDraft(newValue, for: active)
            }
        }
        .confirmationDialog("Delete message?", isPresented: Binding(
            get: { deletingMessage != nil }, set: { if !$0 { deletingMessage = nil } }
        ), presenting: deletingMessage) { message in
            Button("Delete Message", role: .destructive) {
                Task { await client.deleteMessage(message) }
            }
        } message: { message in
            Text(String(message.text.prefix(100)))
        }
        .sheet(isPresented: $showForwardSheet) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(forwardTargetMessages.count > 1
                        ? "Forward \(forwardTargetMessages.count) Messages"
                        : "Forward Message")
                        .wechatFont(16, weight: .semibold)
                    Spacer()
                    if !forwardSelectedChats.isEmpty {
                        Text("\(forwardSelectedChats.count) selected")
                            .wechatFont(12)
                            .foregroundStyle(WeChatTheme.actionText)
                    }
                }

                if let first = forwardTargetMessages.first {
                    Text(forwardTargetMessages.count > 1
                        ? "\(first.text) (+\(forwardTargetMessages.count - 1) more)"
                        : first.text)
                        .wechatFont(12)
                        .lineLimit(2)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(WeChatTheme.subtleSurface)
                        .cornerRadius(6)
                }

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField("Search chats or contacts…", text: $forwardSearch)
                        .textFieldStyle(.plain)
                        .wechatFont(13)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(WeChatTheme.searchFieldBackground)
                .cornerRadius(6)

                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(forwardCandidateNames, id: \.self) { name in
                            let isPicked = forwardSelectedChats.contains(name)
                            Button {
                                if isPicked {
                                    forwardSelectedChats.remove(name)
                                } else {
                                    forwardSelectedChats.insert(name)
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(isPicked ? WeChatTheme.green : .secondary)
                                    WeChatAvatar(name: name, size: 26, cornerRadius: 4)
                                    Text(name)
                                        .wechatFont(14)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(isPicked ? WeChatTheme.green.opacity(0.08) : Color.clear)
                                .cornerRadius(6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(name)
                            .accessibilityAddTraits(isPicked ? .isSelected : [])
                        }
                    }
                }
                .frame(minHeight: 100, idealHeight: 200, maxHeight: 280)

                TextField("Other recipients, separated by commas", text: $forwardManualInput)
                    .accessibilityHint("Separate names with commas")
                    .textFieldStyle(.roundedBorder)
                    .wechatFont(12)

                HStack {
                    Button("Cancel") {
                        showForwardSheet = false
                        forwardTargetMessages = []
                    }
                    .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Send") {
                        var targets = Array(forwardSelectedChats)
                        let extra = forwardManualInput
                            .split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        for e in extra where !targets.contains(e) {
                            targets.append(e)
                        }
                        let msgs = forwardTargetMessages
                        showForwardSheet = false
                        forwardTargetMessages = []
                        client.selectedMessageIds.removeAll()
                        client.isMultiSelectMode = false
                        Task {
                            for m in msgs {
                                await client.forwardMessage(m, toChats: targets)
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(WeChatTheme.chatSelection)
                    .disabled(forwardSelectedChats.isEmpty && forwardManualInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 440, height: 460)
        }
        .sheet(isPresented: Binding(
            get: { lightboxImage != nil },
            set: { if !$0 { lightboxImage = nil } }
        )) {
            if let img = lightboxImage {
                VStack(spacing: 0) {
                    HStack {
                        Text("Image Preview")
                            .wechatFont(16, weight: .semibold)
                        Spacer()
                        Button("Close") { lightboxImage = nil }
                            .keyboardShortcut(.cancelAction)
                    }
                    .padding(12)
                    Divider()
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .accessibilityLabel("Chat image")
                        .frame(minWidth: 420, maxWidth: 820, minHeight: 320, maxHeight: 680)
                        .padding(12)
                }
            }
        }
    }

    private func composer(chatName: String, size: CGSize) -> some View {
        let empty = draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(spacing: 4) {
            TextEditor(text: $draftText)
                .wechatFont(16)
                .frame(height: ChatLayout.editorHeight(available: size.height, scale: scale))
                .scrollContentBackground(.hidden)
                .focused($composing)
                .accessibilityLabel("Message to \(chatName)")
                .accessibilityHint("Return sends. Shift Return inserts a new line.")
                .onKeyPress(.return, phases: .down) { keyPress in
                    if keyPress.modifiers.contains(.shift) { return .ignored }
                    sendDraft()
                    return .handled
                }

            HStack(spacing: size.width < 430 ? 2 : 8) {
                iconButton("Stickers and emoji", "face.smiling") { showStickerPopover.toggle() }
                    .popover(isPresented: $showStickerPopover, arrowEdge: .top) {
                        StickerPickerPopover(client: client, isPresented: $showStickerPopover)
                    }

                if recorder.isRecording {
                    Text("Recording · \(recorder.recordingSeconds)s")
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                } else {
                    iconButton("Send file", "folder") { pickAndSendFile(imagesOnly: false) }
                    iconButton("Send image or video", "photo") { pickAndSendFile(imagesOnly: true) }
                    iconButton("Paste and send clipboard image or file", "doc.on.clipboard", action: pasteClipboardImage)
                        .keyboardShortcut("v", modifiers: [.command, .shift])
                    iconButton("Chat history", "clock.arrow.circlepath") { showChatHistoryPopover.toggle() }
                        .popover(isPresented: $showChatHistoryPopover, arrowEdge: .top) {
                            InChatHistoryPopover(client: client, chatName: chatName)
                        }
                }
                iconButton(recorder.isRecording ? "Stop and send voice message" : "Record voice message",
                           recorder.isRecording ? "stop.circle.fill" : "mic", action: toggleVoiceRecording)
                Spacer(minLength: 2)
                iconButton("Sync messages", "arrow.clockwise") {
                    Task { await client.loadMessages(chatName: chatName, appendOlder: false) }
                }
                .disabled(client.isLoadingMessages)

                Button(action: sendDraft) {
                    Text("Send")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(empty ? Color.primary : Color.white)
                        .frame(width: 62, height: 30)
                        .background(empty ? WeChatTheme.searchFieldBackground : WeChatTheme.chatSelection,
                                    in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .disabled(empty)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Send message (⌘Return)")
            }
        }
        .padding(8)
        .background(WeChatTheme.headerBackground)
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(composing ? Color.accentColor : Color.secondary.opacity(0.55), lineWidth: composing ? 2 : 1)
                .allowsHitTesting(false)
        }
        .padding(8)
        .background(WeChatTheme.chatCanvas)
    }

    private func iconButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17))
                .foregroundStyle(WeChatTheme.metadata)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }

    @ViewBuilder
    private func composerWithMentions(chatName: String, size: CGSize) -> some View {
        // Interactive @Mention Autocomplete Bar
        if !mentionCandidates.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(mentionCandidates, id: \.self) { name in
                        Button {
                            insertMention(name)
                        } label: {
                            HStack(spacing: 5) {
                                WeChatAvatar(name: name, size: 18, cornerRadius: 3)
                                Text("@\(name)")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.primary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(WeChatTheme.surface)
                            .cornerRadius(6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(WeChatTheme.divider, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(WeChatTheme.subtleSurface)
        }

        composer(chatName: chatName, size: size)
    }

    private var emptyWorkspace: some View {
        // Distinct WeChat Relay Empty State (branded teal-emerald relay emblem)
        VStack(spacing: 14) {
            WeChatRelayLogoView(size: 64)
                .opacity(0.88)
            Text("WeChat Relay")
                .wechatFont(15, weight: .semibold)
                .foregroundStyle(.primary.opacity(0.75))
            Text(client.isConnected ? "Select a chat to read messages." : client.statusMessage)
                .wechatFont(13)
                .foregroundStyle(WeChatTheme.metadata)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WeChatTheme.chatCanvas)
    }

    private func sendDraft() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Parse @All / @所有人 and @Username mentions from the draft
        var mentionAll = false
        var mentionUsers: [String] = []
        if trimmed.contains("@All") || trimmed.contains("@all") || trimmed.contains("@所有人") {
            mentionAll = true
        }
        let tokens = trimmed.components(separatedBy: .whitespacesAndNewlines)
        for tok in tokens where tok.hasPrefix("@") && tok.count > 1 {
            let name = String(tok.dropFirst())
            if name.lowercased() != "all" && name != "所有人" {
                mentionUsers.append(name)
            }
        }
        draftText = ""
        Task { await client.sendText(trimmed, mentionUsers: mentionUsers, mentionAll: mentionAll) }
    }

    private func pasteClipboardImage() {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            for url in urls {
                Task { await client.sendUploadedFile(url) }
            }
            return
        }
        guard let img = NSImage(pasteboard: pb),
              let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            client.lastError = "No image or file found on clipboard"
            return
        }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("wechat_paste_\(Int(Date().timeIntervalSince1970)).png")
        do {
            try png.write(to: tmp)
            Task { await client.sendUploadedFile(tmp) }
        } catch {
            client.lastError = "Failed to save clipboard image: \(error.localizedDescription)"
        }
    }

    private func pickAndSendFile(imagesOnly: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if imagesOnly {
            panel.allowedContentTypes = [.image, .movie, .gif]
        }
        if panel.runModal() == .OK {
            for url in panel.urls {
                Task { await client.sendUploadedFile(url) }
            }
        }
    }

    private func toggleVoiceRecording() {
        if recorder.isRecording {
            if let url = recorder.stopRecording() {
                Task { await client.sendUploadedFile(url) }
            }
        } else {
            do {
                try recorder.startRecording()
            } catch {
                client.lastError = "Mic recording failed: \(error.localizedDescription)"
            }
        }
    }

    private func handleDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            handled = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let resolvedURL: URL?
                if let data = item as? Data {
                    resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                } else if let url = item as? URL {
                    resolvedURL = url
                } else if let str = item as? String {
                    resolvedURL = URL(string: str)
                } else {
                    resolvedURL = nil
                }
                if let url = resolvedURL {
                    Task { @MainActor in
                        await client.sendUploadedFile(url)
                    }
                }
            }
        }
        return handled
    }

    private func messageCanvasView(chatName: String) -> some View {
        let pendingRows = client.pendingMessages.filter { $0.chatName == chatName }
        let lastRowID = pendingRows.last?.id ?? client.messages.last?.id
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 18) {
                    if client.messages.isEmpty && pendingRows.isEmpty && !client.isLoadingMessages {
                        Text("No messages loaded")
                            .wechatFont(15, weight: .medium)
                            .foregroundStyle(WeChatTheme.metadata)
                    }
                    Button {
                        Task { await client.loadMessages(chatName: chatName, appendOlder: !client.messages.isEmpty) }
                    } label: {
                        Text(client.messages.isEmpty ? "Reload messages" : "View earlier messages")
                            .wechatFont(13)
                            .frame(minHeight: 26)
                            .foregroundStyle(WeChatTheme.linkBlue)
                    }
                    .buttonStyle(.plain)
                    .disabled(client.isLoadingMessages)
                    .padding(.top, 4)

                    let messages = client.messages
                    ForEach(Array(messages.enumerated()), id: \.element.id) { index, msg in
                        let showTime = index == 0 || messages[index - 1].time != msg.time
                        messageRowView(msg: msg, chatName: chatName, showTime: showTime)
                            .id(msg.id)
                    }

                    ForEach(pendingRows) { pending in
                        PendingMessageRow(
                            pending: pending,
                            onRetry: { Task { await client.retryPendingMessage(pending) } },
                            onDismiss: { client.dismissPendingMessage(pending) }
                        )
                        .id(pending.id)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(WeChatTheme.chatCanvas)
            .accessibilityLabel("Messages in \(chatName)")
            .defaultScrollAnchor(.bottom)
            .onChange(of: lastRowID, initial: true) { previous, lastId in
                guard let lastId else { return }
                withAnimation(reduceMotion || previous == nil ? nil : .easeOut(duration: 0.15)) {
                    proxy.scrollTo(lastId, anchor: .bottom)
                }
            }
        }
    }

    private func messageRowView(msg: ChatMessage, chatName: String, showTime: Bool) -> some View {
        MessageBubbleRow(
            msg: msg,
            chatName: chatName,
            client: client,
            audioPlayer: audioPlayer,
            showTime: showTime,
            isSelectMode: client.isMultiSelectMode,
            isSelected: client.selectedMessageIds.contains(msg.id),
            onToggleSelect: {
                if client.selectedMessageIds.contains(msg.id) {
                    client.selectedMessageIds.remove(msg.id)
                } else {
                    client.selectedMessageIds.insert(msg.id)
                }
            },
            onEnterSelectMode: {
                client.isMultiSelectMode = true
                client.selectedMessageIds.insert(msg.id)
            },
            onQuote: { client.quotedMessage = msg },
            onForward: {
                forwardTargetMessages = [msg]
                forwardSelectedChats = []
                forwardSearch = ""
                forwardManualInput = ""
                showForwardSheet = true
            },
            onFavorite: { Task { await client.favoriteMessage(msg) } },
            onTranscribe: { Task { await client.transcribeVoice(message: msg) } },
            onDownloadMedia: { Task { await downloadMediaForMessage(msg) } },
            onOpenImage: { img in lightboxImage = img },
            onRecall: { Task { await client.recallMessage(msg) } },
            onDelete: { deletingMessage = msg }
        )
    }

    private func downloadMediaForMessage(_ msg: ChatMessage) async {
        guard let chat = client.activeChat else { return }
        if let localURL = await client.fetchAndCacheMedia(for: msg, chatName: chat),
           let data = try? Data(contentsOf: localURL) {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = localURL.lastPathComponent
            if panel.runModal() == .OK, let dest = panel.url {
                try? data.write(to: dest)
            }
        }
    }
}

// MARK: - Official Pointed Message Bubble Row (with Inline Media & Audio Playback)

struct MessageBubbleRow: View {
    let msg: ChatMessage
    let chatName: String
    @ObservedObject var client: WeChatRelayClient
    @ObservedObject var audioPlayer: AudioPlaybackController
    var showTime: Bool = true
    var isSelectMode: Bool = false
    var isSelected: Bool = false
    var onToggleSelect: () -> Void = {}
    var onEnterSelectMode: () -> Void = {}
    let onQuote: () -> Void
    let onForward: () -> Void
    let onFavorite: () -> Void
    let onTranscribe: () -> Void
    let onDownloadMedia: () -> Void
    let onOpenImage: (NSImage) -> Void
    let onRecall: () -> Void
    let onDelete: () -> Void
    @State private var isOpeningLink = false
    @State private var expandForwarded = false

    private var sender: String {
        msg.sender == "SELF" ? "You" : (msg.sender_name ?? chatName)
    }

    var body: some View {
        if msg.sender == "SYSTEM" {
            Text(msg.text)
                .wechatFont(12)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.10))
                .cornerRadius(4)
                .frame(maxWidth: .infinity)
        } else {
            let isSelf = msg.sender == "SELF"
            VStack(spacing: 6) {
                if showTime, let t = msg.time, !t.isEmpty {
                    Text(t)
                        .wechatFont(13)
                        .foregroundStyle(WeChatTheme.metadata)
                        .padding(.vertical, 2)
                }

                HStack(alignment: .top, spacing: 8) {
                    if isSelectMode {
                        Button(action: onToggleSelect) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 16))
                                .foregroundStyle(isSelected ? WeChatTheme.green : .secondary)
                                .frame(width: 26, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Select message from \(sender): \(msg.text)")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }

                    if isSelf {
                        Spacer(minLength: 16)
                    } else {
                        WeChatAvatar(name: msg.sender_name ?? chatName, size: 42, cornerRadius: 6)
                            .accessibilityHidden(true)
                    }

                    VStack(alignment: isSelf ? .trailing : .leading, spacing: 4) {
                        if !isSelf, let senderName = msg.sender_name, !senderName.isEmpty, senderName != chatName {
                            Text(senderName)
                                .wechatFont(12)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 8)
                        }

                        bubbleContent(isSelf: isSelf)
                            .accessibilityAction(named: "Quote", onQuote)
                            .accessibilityAction(named: "Forward", onForward)
                            .accessibilityAction(named: "Select", onEnterSelectMode)
                            .contextMenu {
                                Button("Copy") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(msg.text, forType: .string)
                                }
                                Button("Quote") { onQuote() }
                                Button("Forward...") { onForward() }
                                Button("Select...") { onEnterSelectMode() }
                                Button("Favorites") { onFavorite() }
                                if msg.isVoiceMessage {
                                    Button("Convert to Text (转文字)") { onTranscribe() }
                                }
                                if msg.isLinkMessage {
                                    Button("Open Link") {
                                        Task {
                                            isOpeningLink = true
                                            defer { isOpeningLink = false }
                                            if let url = await client.readChatLink(msg) {
                                                NSWorkspace.shared.open(url)
                                            }
                                        }
                                    }
                                }
                                Button("Save As...") { onDownloadMedia() }
                                Divider()
                                if isSelf {
                                    Button("Recall") { onRecall() }
                                }
                                Button("Delete", role: .destructive) { onDelete() }
                            }

                        // Expandable merged forwarded messages
                        if let fwd = msg.forwarded_messages, !fwd.isEmpty {
                            DisclosureGroup(isExpanded: $expandForwarded) {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(fwd) { sub in
                                        HStack(alignment: .top, spacing: 6) {
                                            Text((sub.sender_name ?? sub.sender) + ":")
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                            Text(sub.text)
                                                .wechatFont(13)
                                                .foregroundStyle(.primary)
                                                .textSelection(.enabled)
                                        }
                                    }
                                }
                                .padding(.top, 4)
                            } label: {
                                Label("Chat History (\(fwd.count) messages)", systemImage: "doc.on.doc")
                                    .wechatFont(13, weight: .medium)
                                    .foregroundStyle(WeChatTheme.linkBlue)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(maxWidth: 280, alignment: .leading)
                            .background(WeChatTheme.surface)
                            .cornerRadius(6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(WeChatTheme.divider, lineWidth: 1)
                            )
                            .padding(isSelf ? .trailing : .leading, 6)
                        }

                        // Official quoted reply chip below bubble
                        if let qt = msg.quoted_text, !qt.isEmpty {
                            Text(qt)
                                .wechatFont(12)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(WeChatTheme.quoteChip)
                                .cornerRadius(4)
                                .padding(isSelf ? .trailing : .leading, 6)
                        }
                    }

                    if isSelf {
                        WeChatAvatar(name: "Me", size: 42, cornerRadius: 6, customColor: WeChatTheme.chatSelection)
                            .accessibilityHidden(true)
                    } else {
                        Spacer(minLength: 16)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func bubbleContent(isSelf: Bool) -> some View {
        if msg.isVoiceMessage {
            voiceBubble(isSelf: isSelf)
        } else if msg.isImageMessage || msg.isStickerMessage {
            imageOrStickerBubble(isSelf: isSelf)
        } else if msg.isFileMessage || msg.isVideoMessage {
            fileCardBubble(isSelf: isSelf)
        } else if msg.isLinkMessage {
            linkCardBubble(isSelf: isSelf)
        } else {
            Text(msg.text)
                .wechatFont(17)
                .accessibilityLabel("\(sender): \(msg.text)")
                .foregroundStyle(isSelf ? Color.black.opacity(0.92) : Color.primary)
                .textSelection(.enabled)
                .padding(.leading, isSelf ? 12 : 18)
                .padding(.trailing, isSelf ? 18 : 12)
                .padding(.vertical, 9)
                .background(
                    WeChatBubbleShape(isSelf: isSelf)
                        .fill(isSelf ? WeChatTheme.selfBubble : WeChatTheme.otherBubble)
                )
        }
    }

    private func linkCardBubble(isSelf: Bool) -> some View {
        Button {
            Task {
                isOpeningLink = true
                defer { isOpeningLink = false }
                if let url = await client.readChatLink(msg) {
                    NSWorkspace.shared.open(url)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(msg.text)
                            .wechatFont(15, weight: .medium)
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                        Text(isOpeningLink ? "Opening link..." : "Open link")
                            .wechatFont(12)
                            .foregroundStyle(WeChatTheme.linkBlue)
                    }
                    Spacer(minLength: 4)
                    if isOpeningLink {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "link.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(WeChatTheme.linkBlue.opacity(0.85))
                    }
                }
                Divider()
                HStack(spacing: 4) {
                    Image(systemName: "safari")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text("WeChat Link")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .frame(idealWidth: 248, maxWidth: 264, alignment: .leading)
            .background(WeChatTheme.surface)
            .cornerRadius(6)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(WeChatTheme.divider, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .padding(isSelf ? .trailing : .leading, 6)
    }

    private func voiceBubble(isSelf: Bool) -> some View {
        let isPlaying = audioPlayer.playingMessageId == msg.id
        let isLoading = client.loadingMediaIds.contains(msg.id)
        let dur = msg.voice_duration_sec ?? 3
        let bubbleWidth = min(220, max(96, CGFloat(dur) * 9 + 72))

        return VStack(alignment: isSelf ? .trailing : .leading, spacing: 4) {
            HStack(spacing: 8) {
                if isSelf {
                    Text("\(dur)\"")
                        .wechatFont(14)
                        .foregroundStyle(.black.opacity(0.85))
                    Spacer(minLength: 8)
                    if isLoading {
                        ProgressView().controlSize(.small).scaleEffect(0.65)
                    } else {
                        Image(systemName: isPlaying ? "waveform" : "wave.3.left")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.black.opacity(0.85))
                    }
                } else {
                    if isLoading {
                        ProgressView().controlSize(.small).scaleEffect(0.65)
                    } else {
                        Image(systemName: isPlaying ? "waveform" : "wave.3.right")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.primary)
                    }
                    Spacer(minLength: 8)
                    Text("\(dur)\"")
                        .wechatFont(14)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: bubbleWidth)
            .padding(.leading, isSelf ? 12 : 18)
            .padding(.trailing, isSelf ? 18 : 12)
            .padding(.vertical, 9)
            .background(
                WeChatBubbleShape(isSelf: isSelf)
                    .fill(isSelf ? WeChatTheme.selfBubble : WeChatTheme.otherBubble)
            )
            .actionButton("\(isPlaying ? "Stop" : "Play") voice message from \(sender), \(dur) seconds") {
                Task {
                    if let url = await client.fetchAndCacheMedia(for: msg, chatName: chatName) {
                        audioPlayer.play(url: url, messageId: msg.id)
                    }
                }
            }

            HStack(spacing: 6) {
                Button("Transcribe") { onTranscribe() }
                    .wechatFont(12)
                    .accessibilityLabel("Transcribe voice message")
                    .buttonStyle(.borderless)
                    .foregroundStyle(WeChatTheme.linkBlue)
                if isPlaying {
                    Text("Playing…")
                        .font(.system(size: 10.5))
                        .foregroundStyle(WeChatTheme.actionText)
                }
            }
            .padding(isSelf ? .trailing : .leading, 8)

            // If voice was transcribed and has text beyond duration
            if msg.voice_transcribed == true && msg.text.count > 4 {
                Text(msg.text)
                    .wechatFont(14)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(WeChatTheme.otherBubble)
                    .cornerRadius(4)
                    .padding(isSelf ? .trailing : .leading, 6)
            }
        }
    }

    private func imageOrStickerBubble(isSelf: Bool) -> some View {
        let cachedImg = client.cachedMediaImages[msg.id]
        let isLoading = client.loadingMediaIds.contains(msg.id)
        let isSticker = msg.isStickerMessage

        return Group {
            if let img = cachedImg {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: isSticker ? 140 : 240, maxHeight: isSticker ? 140 : 240)
                    .cornerRadius(5)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(WeChatTheme.divider, lineWidth: isSticker ? 0 : 1)
                    )
                    .actionButton("Open \(isSticker ? "sticker" : "image") from \(sender)") { onOpenImage(img) }
            } else {
                HStack(spacing: 10) {
                    if isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: isSticker ? "face.smiling" : "photo.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(WeChatTheme.actionText)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isSticker ? "Sticker" : "Image")
                            .wechatFont(14, weight: .medium)
                        Text(isLoading ? "Loading from WeChat…" : "Load preview")
                            .wechatFont(12)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(WeChatTheme.surface)
                .cornerRadius(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(WeChatTheme.divider, lineWidth: 1)
                )
                .actionButton("Load \(isSticker ? "sticker" : "image") from \(sender)") {
                    Task { _ = await client.fetchAndCacheMedia(for: msg, chatName: chatName) }
                }
                .task(id: msg.id) {
                    if client.cachedMediaImages[msg.id] == nil && !client.loadingMediaIds.contains(msg.id) {
                        _ = await client.fetchAndCacheMedia(for: msg, chatName: chatName)
                    }
                }
            }
        }
        .padding(isSelf ? .trailing : .leading, 6)
    }

    private func fileCardBubble(isSelf: Bool) -> some View {
        let isVideo = msg.isVideoMessage
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(msg.text)
                    .wechatFont(15)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(isVideo ? "Save video" : "Save file")
                    .wechatFont(12)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(isVideo ? Color.black.opacity(0.75) : WeChatTheme.green.opacity(0.14))
                    .frame(width: 40, height: 40)
                Image(systemName: isVideo ? "play.fill" : "doc.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(isVideo ? .white : WeChatTheme.green)
            }
        }
        .frame(idealWidth: 230, maxWidth: 248)
        .padding(11)
        .background(WeChatTheme.surface)
        .cornerRadius(5)
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(WeChatTheme.divider, lineWidth: 1)
        )
        .actionButton("Save \(isVideo ? "video" : "file") from \(sender): \(msg.text)", action: onDownloadMedia)
        .help(msg.text)
        .padding(isSelf ? .trailing : .leading, 6)
    }
}

// MARK: - In-Chat History Search Popover

struct InChatHistoryPopover: View {
    @ObservedObject var client: WeChatRelayClient
    let chatName: String
    @State private var query = ""
    @State private var category = "all"
    @State private var results: [SearchHit] = []
    @State private var isSearching = false
    @State private var historyStatus = "Enter a keyword or choose a category."
    @State private var requestID = UUID()

    private let categories = [
        ("all", "All"),
        ("files", "Files"),
        ("links", "Links"),
        ("images", "Photos & Videos")
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search this chat", text: $query)
                    .wechatFont(14)
                    .accessibilityLabel("Search chat history in \(chatName)")
                    .textFieldStyle(.plain)
                    .onSubmit { runSearch() }
                if isSearching {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(10)
            .background(WeChatTheme.searchFieldBackground)

            HStack(spacing: 8) {
                ForEach(categories, id: \.0) { key, label in
                    Button(label) {
                        category = key
                        runSearch()
                    }
                    .font(.system(size: 11.5, weight: category == key ? .semibold : .regular))
                    .foregroundStyle(category == key ? WeChatTheme.actionText : WeChatTheme.metadata)
                    .accessibilityAddTraits(category == key ? .isSelected : [])
                    .buttonStyle(.borderless)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if results.isEmpty {
                        Text(isSearching ? "Searching…" : historyStatus)
                            .wechatFont(13)
                            .foregroundStyle(.secondary)
                            .padding(16)
                    } else {
                        ForEach(results) { hit in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(hit.sender ?? chatName)
                                        .font(.system(size: 11.5, weight: .semibold))
                                    Spacer()
                                    if let t = hit.time {
                                        Text(t).font(.system(size: 10)).foregroundStyle(.secondary)
                                    }
                                }
                                Text(hit.text)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.primary)
                                    .lineLimit(3)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            Divider()
                        }
                    }
                }
            }
        }
        .frame(width: 360, height: 380)
    }

    private func runSearch() {
        isSearching = true
        results = []
        let id = UUID()
        requestID = id
        let query = query
        let category = category
        Task {
            let res = await client.invoke(tool: "search_chat_history", args: [
                "chat_name": chatName,
                "category": category,
                "query": query,
                "limit": 30
            ])
            guard requestID == id else { return }
            isSearching = false
            historyStatus = "Couldn’t load chat history. Try again."
            if let raw = res["hits"],
               let d = try? JSONSerialization.data(withJSONObject: raw),
               let parsed = try? JSONDecoder().decode([SearchHit].self, from: d) {
                results = parsed
                historyStatus = "No matching messages."
            }
        }
    }
}

// MARK: - Official Slide-Over Chat & Group Info Drawer

struct ChatInfoDrawerView: View {
    @ObservedObject var client: WeChatRelayClient
    @Binding var isPresented: Bool
    @State private var newRemark = ""
    @State private var newGroupName = ""
    @State private var newGroupRemark = ""
    @State private var newMyAliasInGroup = ""
    @State private var newNotice = ""
    @State private var memberInput = ""
    @State private var leavingGroup = false

    private var currentChat: ChatSession? {
        client.chats.first { $0.name == client.activeChat }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Header
                HStack {
                    Text("Chat Info")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Button {
                        isPresented = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Close chat info")
                    .keyboardShortcut(.cancelAction)
                }

                if let name = client.activeChat {
                    HStack(spacing: 12) {
                        WeChatAvatar(name: name, size: 42, cornerRadius: 6)
                            .accessibilityHidden(true)
                        Text(name)
                            .wechatFont(14, weight: .semibold)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Divider()

                // Official Toggle Rows (Mute / Sticky on Top)
                if let chat = currentChat {
                    VStack(spacing: 10) {
                        HStack {
                            Text("Sticky on Top")
                                .font(.system(size: 12.5))
                            Spacer()
                            Toggle("Sticky on Top", isOn: Binding(
                                get: { chat.pinned },
                                set: { val in
                                    Task {
                                        await client.manageChatSession(
                                            chatName: chat.name,
                                            action: val ? "pin" : "unpin"
                                        )
                                    }
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                        }
                        HStack {
                            Text("Mute Notifications")
                                .font(.system(size: 12.5))
                            Spacer()
                            Toggle("Mute Notifications", isOn: Binding(
                                get: { chat.muted },
                                set: { val in
                                    Task {
                                        await client.manageChatSession(
                                            chatName: chat.name,
                                            action: val ? "mute" : "unmute"
                                        )
                                    }
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                        }
                    }
                    Divider()
                }

                // OCR Drawer Details
                if !client.chatInfoLines.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Detected Details")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        ForEach(client.chatInfoLines.prefix(8), id: \.self) { line in
                            Text(line)
                                .wechatFont(12)
                                .foregroundStyle(.primary)
                        }
                    }
                    Divider()
                }

                // Remark / Alias
                VStack(alignment: .leading, spacing: 6) {
                    Text("Remark")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("Set remark…", text: $newRemark)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button("Save") {
                            guard let chat = client.activeChat, !newRemark.isEmpty else { return }
                            let remark = newRemark
                            Task {
                                let res = await client.invoke(tool: "edit_contact_info", args: [
                                    "chat_name": chat,
                                    "remark": remark
                                ])
                                if res["ok"] as? Bool == true {
                                    newRemark = ""
                                } else {
                                    client.lastError = res["error"] as? String ?? "Failed to update remark"
                                }
                            }
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                }

                Divider()

                // Group Management
                VStack(alignment: .leading, spacing: 8) {
                    Text("Group Settings")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 6) {
                        TextField("Group name…", text: $newGroupName)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button("Rename") {
                            guard let chat = client.activeChat, !newGroupName.isEmpty else { return }
                            let target = newGroupName
                            Task {
                                let res = await client.invoke(tool: "manage_group_chat", args: [
                                    "chat_name": chat,
                                    "action": "rename_group",
                                    "new_name": target,
                                    "confirm": true
                                ])
                                if res["ok"] as? Bool == true {
                                    newGroupName = ""
                                } else {
                                    client.lastError = res["error"] as? String ?? "Failed to rename group"
                                }
                            }
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }

                    HStack(spacing: 6) {
                        TextField("Member name…", text: $memberInput)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button("+") {
                            guard let chat = client.activeChat, !memberInput.isEmpty else { return }
                            let member = memberInput
                            Task {
                                let res = await client.invoke(tool: "manage_group_chat", args: [
                                    "chat_name": chat,
                                    "action": "invite_members",
                                    "members": [member],
                                    "confirm": true
                                ])
                                if res["ok"] as? Bool == true {
                                    memberInput = ""
                                } else {
                                    client.lastError = res["error"] as? String ?? "Failed to invite member"
                                }
                            }
                        }
                        .accessibilityLabel("Invite member")
                        .help("Invite member")
                        .disabled(memberInput.trimmingCharacters(in: .whitespaces).isEmpty)
                        .controlSize(.small)
                        .fixedSize()
                        Button("-") {
                            guard let chat = client.activeChat, !memberInput.isEmpty else { return }
                            let member = memberInput
                            Task {
                                let res = await client.invoke(tool: "manage_group_chat", args: [
                                    "chat_name": chat,
                                    "action": "remove_members",
                                    "members": [member],
                                    "confirm": true
                                ])
                                if res["ok"] as? Bool == true {
                                    memberInput = ""
                                } else {
                                    client.lastError = res["error"] as? String ?? "Failed to remove member"
                                }
                            }
                        }
                        .accessibilityLabel("Remove member")
                        .help("Remove member")
                        .disabled(memberInput.trimmingCharacters(in: .whitespaces).isEmpty)
                        .controlSize(.small)
                        .fixedSize()
                    }

                    HStack(spacing: 6) {
                        TextField("Group notice…", text: $newNotice)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button("Post") {
                            guard let chat = client.activeChat, !newNotice.isEmpty else { return }
                            let notice = newNotice
                            Task {
                                let res = await client.invoke(tool: "manage_group_chat", args: [
                                    "chat_name": chat,
                                    "action": "edit_notice",
                                    "notice": notice,
                                    "confirm": true
                                ])
                                if res["ok"] as? Bool == true {
                                    newNotice = ""
                                } else {
                                    client.lastError = res["error"] as? String ?? "Failed to update group notice"
                                }
                            }
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }

                    HStack(spacing: 6) {
                        TextField("Private remark", text: $newGroupRemark)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button("Save") {
                            guard let chat = client.activeChat, !newGroupRemark.isEmpty else { return }
                            let remark = newGroupRemark
                            Task {
                                let res = await client.invoke(tool: "edit_group_chat_info", args: [
                                    "chat_name": chat,
                                    "group_remark": remark
                                ])
                                if res["ok"] as? Bool == true {
                                    newGroupRemark = ""
                                } else {
                                    client.lastError = res["error"] as? String ?? "Failed to update group remark"
                                }
                            }
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }

                    HStack(spacing: 6) {
                        TextField("Group alias", text: $newMyAliasInGroup)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button("Save") {
                            guard let chat = client.activeChat, !newMyAliasInGroup.isEmpty else { return }
                            let alias = newMyAliasInGroup
                            Task {
                                _ = await client.invoke(tool: "edit_group_chat_info", args: [
                                    "chat_name": chat,
                                    "my_alias_in_group": alias
                                ])
                                newMyAliasInGroup = ""
                            }
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                }

                Divider()

                // Danger Zone (just like bottom of official WeChat drawer)
                VStack(spacing: 8) {
                    Button {
                        guard let chat = client.activeChat else { return }
                        Task { _ = await client.invoke(tool: "manage_contact", args: ["chat_name": chat, "action": "star", "confirm": true]) }
                    } label: {
                        Text("Star Contact")
                            .font(.system(size: 12))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(role: .destructive) {
                        leavingGroup = true
                    } label: {
                        Text("Leave Group…")
                            .font(.system(size: 12))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .confirmationDialog("Leave this group?", isPresented: $leavingGroup) {
                        Button("Leave \(client.activeChat ?? "Group")", role: .destructive) {
                            guard let chat = client.activeChat else { return }
                            Task { _ = await client.invoke(tool: "manage_group_chat", args: ["chat_name": chat, "action": "leave_group", "confirm": true]) }
                        }
                    }
                }
            }
            .padding(16)
        }
        .background(WeChatTheme.surface)
    }
}

// MARK: - Official Sticker & Emoji Picker Popover

struct StickerPickerPopover: View {
    @ObservedObject var client: WeChatRelayClient
    @Binding var isPresented: Bool
    @State private var tab = 0

    var body: some View {
        VStack(spacing: 10) {
            Picker("Sticker Tab", selection: $tab) {
                Text("Emoji").tag(0)
                Text("Favorites").tag(1)
            }
            .labelsHidden()
            .pickerStyle(.segmented)

            ScrollView {
                if tab == 0 {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 6) {
                        ForEach(builtInWeChatEmojis) { preset in
                            Button {
                                Task { await client.sendSticker(emojiCode: preset.code) }
                                isPresented = false
                            } label: {
                                Text(preset.glyph)
                                    .font(.system(size: 22))
                                    .frame(width: 38, height: 38)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Send \(preset.label)")
                            .help("\(preset.label) \(preset.code)")
                        }
                    }
                } else {
                    Text("Numbers match the order in WeChat. Selecting one sends it immediately.")
                        .font(.callout)
                        .foregroundStyle(WeChatTheme.metadata)
                        .fixedSize(horizontal: false, vertical: true)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 8) {
                        ForEach(1...15, id: \.self) { idx in
                            Button {
                                Task { await client.sendSticker(favoriteIndex: idx) }
                                isPresented = false
                            } label: {
                                VStack(spacing: 2) {
                                    Image(systemName: "sparkles.rectangle.stack")
                                        .font(.system(size: 17))
                                        .foregroundStyle(WeChatTheme.actionText)
                                    Text("#\(idx)").font(.caption2)
                                }
                                .frame(width: 48, height: 48)
                                .background(WeChatTheme.subtleSurface)
                                .cornerRadius(6)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Send favorite sticker \(idx)")
                        }
                    }
                }
            }
            .frame(height: 220)

            Divider()

            Button {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.gif, .png, .webP, .jpeg]
                if panel.runModal() == .OK, let url = panel.url {
                    Task { await client.sendSticker(fileURL: url) }
                    isPresented = false
                }
            } label: {
                Label("Send Custom Sticker…", systemImage: "photo.badge.plus")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(WeChatTheme.actionText)
        }
        .padding(14)
        .frame(width: 320)
    }
}

private struct PendingMessageRow: View {
    let pending: PendingOutgoingMessage
    let onRetry: () -> Void
    let onDismiss: () -> Void

    private var isSending: Bool { pending.status == .sending }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Spacer(minLength: 12)
            switch pending.status {
            case .sending:
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
            case .failed(let err):
                HStack(spacing: 4) {
                    Button(action: onRetry) {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(WeChatTheme.actionText)
                            .frame(minWidth: 52, minHeight: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Retry sending. \(err)")
                    .help("Send failed: \(err) — Click to retry")

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(WeChatTheme.metadata)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss failed message")
                    .help("Dismiss failed message")
                }
            }
            Text(pending.text)
                .wechatFont(17)
                .foregroundStyle(Color.black.opacity(0.88))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(WeChatTheme.selfBubble.opacity(isSending ? 0.72 : 0.9))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            WeChatAvatar(name: "Me", size: 42, cornerRadius: 6, customColor: WeChatTheme.chatSelection)
                .accessibilityHidden(true)
        }
    }
}
