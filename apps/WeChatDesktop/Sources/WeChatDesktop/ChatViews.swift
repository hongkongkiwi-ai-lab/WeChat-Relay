import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Official macOS WeChat 4.x Chat List Sidebar

struct ChatListSidebar: View {
    @ObservedObject var client: WeChatRelayClient
    @Binding var searchText: String
    @Binding var selectedTab: AppTab
    @State private var unreadOnly = false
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
            // Official top search bar + "+" quick action button (52pt height aligned with detail header)
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 12))
                    TextField("Search", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(WeChatTheme.searchFieldBackground)
                .cornerRadius(4)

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
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.75))
                        .frame(width: 26, height: 26)
                        .background(WeChatTheme.searchFieldBackground)
                        .cornerRadius(4)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Start Group Chat / Add Contacts")
            }
            .padding(.horizontal, 12)
            .frame(height: 52)
            .background(WeChatTheme.sidebarBackground)

            Rectangle()
                .fill(WeChatTheme.divider)
                .frame(height: 1)

            // Unread filter banner when active
            if unreadOnly {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(WeChatTheme.green)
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
                    .foregroundStyle(WeChatTheme.green)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(WeChatTheme.pinnedRow)
            }

            // Chat list
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(sortedChats) { chat in
                        ChatRowView(chat: chat, isSelected: client.activeChat == chat.name)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                Task { await client.selectChat(chat.name) }
                            }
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
                                    Task { await client.manageChatSession(chatName: chat.name, action: "delete") }
                                }
                            }
                    }
                }
            }
            .background(WeChatTheme.sidebarBackground)
        }
        .background(WeChatTheme.sidebarBackground)
        .sheet(isPresented: $showCreateGroupSheet) {
            QuickCreateGroupSheet(client: client, isPresented: $showCreateGroupSheet)
        }
        .sheet(isPresented: $showAddContactSheet) {
            QuickAddContactSheet(client: client, isPresented: $showAddContactSheet)
        }
    }
}

struct ChatRowView: View {
    let chat: ChatSession
    let isSelected: Bool

    private var rowBackground: Color {
        if isSelected { return WeChatTheme.selectedRow }
        if chat.pinned { return WeChatTheme.pinnedRow }
        return Color.clear
    }

    var body: some View {
        HStack(spacing: 11) {
            // Official 40×40 4pt-radius avatar + red unread pill/dot
            ZStack(alignment: .topTrailing) {
                WeChatAvatar(name: chat.name, size: 40, cornerRadius: 4)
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

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(chat.name)
                        .wechatFont(13.5, weight: .regular)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let t = chat.time, !t.isEmpty {
                        Text(t)
                            .wechatFont(10.5)
                            .foregroundStyle(.secondary.opacity(0.8))
                    }
                }

                HStack(spacing: 3) {
                    if chat.mentioned_me {
                        Text("[You were mentioned]")
                            .wechatFont(11.5, weight: .medium)
                            .foregroundStyle(WeChatTheme.badgeRed)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if chat.has_draft {
                        Text("[Draft]")
                            .wechatFont(11.5, weight: .medium)
                            .foregroundStyle(WeChatTheme.badgeRed)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Text(chat.preview ?? "")
                        .wechatFont(11.5)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if chat.muted {
                        Image(systemName: "bell.slash")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary.opacity(0.65))
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(rowBackground)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(chat.name)
        .accessibilityValue([
            chat.unread ? "\(chat.unread_count ?? 1) unread" : nil,
            chat.pinned ? "Pinned" : nil,
            chat.muted ? "Muted" : nil,
            chat.preview
        ].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Official macOS WeChat 4.x Chat Detail View

struct ChatDetailView: View {
    @ObservedObject var client: WeChatRelayClient
    @StateObject private var recorder = VoiceRecorder()
    @StateObject private var audioPlayer = AudioPlaybackController.shared
    @State private var draftText = ""
    @State private var showStickerPopover = false
    @State private var showInfoDrawer = false
    @State private var showChatHistoryPopover = false
    @State private var forwardTargetMessages: [ChatMessage] = []
    @State private var showForwardSheet = false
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
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if let chatName = client.activeChat {
                    // Official 52pt Chat Header Bar
                    HStack(spacing: 8) {
                        Text(chatName)
                            .font(.system(size: 15.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if client.isLoadingMessages {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.7)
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
                        .buttonStyle(.borderless)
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
                        .buttonStyle(.borderless)
                        .help("Chat Info")
                    }
                    .padding(.horizontal, 20)
                    .frame(height: 52)
                    .background(WeChatTheme.headerBackground)

                    Rectangle()
                        .fill(WeChatTheme.divider)
                        .frame(height: 1)

                    // Message Canvas
                    messageCanvasView(chatName: chatName)
                    .overlay(
                        RoundedRectangle(cornerRadius: 0)
                            .stroke(WeChatTheme.green, lineWidth: isDropTargeted ? 2.5 : 0)
                    )
                    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                        handleDroppedFiles(providers)
                    }

                    Rectangle()
                        .fill(WeChatTheme.divider)
                        .frame(height: 1)

                    // Quoted Reply Preview Banner
                    if let q = client.quotedMessage {
                        HStack(spacing: 8) {
                            Rectangle()
                                .fill(WeChatTheme.green)
                                .frame(width: 2.5, height: 18)
                                .cornerRadius(1.5)
                            Text("\(q.sender_name ?? (q.sender == "SELF" ? "Me" : chatName)): \(q.text)")
                                .font(.system(size: 11.5))
                                .lineLimit(1)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                client.quotedMessage = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .background(WeChatTheme.headerBackground)
                    }

                    // Official WeChat Composer Toolbar (Smiley, Folder, Photo, Chat History, Mic)
                    HStack(spacing: 16) {
                        Button {
                            showStickerPopover.toggle()
                        } label: {
                            Image(systemName: "face.smiling")
                                .font(.system(size: 17))
                                .foregroundStyle(.primary.opacity(0.65))
                        }
                        .buttonStyle(.borderless)
                        .help("Stickers & Emojis")
                        .popover(isPresented: $showStickerPopover, arrowEdge: .top) {
                            StickerPickerPopover(client: client, isPresented: $showStickerPopover)
                        }

                        Button {
                            pickAndSendFile(imagesOnly: false)
                        } label: {
                            Image(systemName: "folder")
                                .font(.system(size: 16))
                                .foregroundStyle(.primary.opacity(0.65))
                        }
                        .buttonStyle(.borderless)
                        .help("Send File")

                        Button {
                            pickAndSendFile(imagesOnly: true)
                        } label: {
                            Image(systemName: "photo")
                                .font(.system(size: 16))
                                .foregroundStyle(.primary.opacity(0.65))
                        }
                        .buttonStyle(.borderless)
                        .help("Send Image / Video")

                        Button {
                            pasteClipboardImage()
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                                .font(.system(size: 15.5))
                                .foregroundStyle(.primary.opacity(0.65))
                        }
                        .buttonStyle(.borderless)
                        .help("Paste & Send Clipboard Image (Cmd+Shift+V)")
                        .keyboardShortcut("v", modifiers: [.command, .shift])

                        Button {
                            showChatHistoryPopover.toggle()
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 16))
                                .foregroundStyle(.primary.opacity(0.65))
                        }
                        .buttonStyle(.borderless)
                        .help("Chat History")
                        .popover(isPresented: $showChatHistoryPopover, arrowEdge: .top) {
                            InChatHistoryPopover(client: client, chatName: chatName)
                        }

                        Button {
                            toggleVoiceRecording()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: recorder.isRecording ? "stop.circle.fill" : "mic")
                                    .font(.system(size: 16))
                                    .foregroundStyle(recorder.isRecording ? WeChatTheme.badgeRed : .primary.opacity(0.65))
                                if recorder.isRecording {
                                    Text("\(recorder.recordingSeconds)s · Stop")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(WeChatTheme.badgeRed)
                                        .lineLimit(1)
                                        .fixedSize()
                                }
                            }
                        }
                        .buttonStyle(.borderless)
                        .help("Record & Send Voice Message")

                        Spacer()

                        Button {
                            Task { await client.loadMessages(chatName: chatName, appendOlder: false) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13.5))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Sync Messages")
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                    .background(WeChatTheme.headerBackground)

                    // Multi-Select Batch Action Bar
                    if client.isMultiSelectMode {
                        HStack(spacing: 14) {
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
                            .tint(WeChatTheme.green)
                            .controlSize(.small)
                            .disabled(client.selectedMessageIds.isEmpty)

                            Button(role: .destructive) {
                                let chosen = client.messages.filter { client.selectedMessageIds.contains($0.id) }
                                Task {
                                    for m in chosen {
                                        await client.deleteMessage(m)
                                    }
                                    client.selectedMessageIds.removeAll()
                                    client.isMultiSelectMode = false
                                }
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
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(WeChatTheme.subtleSurface)
                    }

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
                        .background(WeChatTheme.subtleSurface)
                    }

                    // Official Borderless Text Composer + Bottom-Right Send Button
                    VStack(spacing: 0) {
                        TextEditor(text: $draftText)
                            .wechatFont(13.5)
                            .frame(minHeight: 72, maxHeight: 140)
                            .scrollContentBackground(.hidden)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 4)
                            .accessibilityLabel("Message input for \(chatName)")
                            .onKeyPress(.return, phases: .down) { keyPress in
                                if keyPress.modifiers.contains(.shift) {
                                    return .ignored
                                }
                                sendDraft()
                                return .handled
                            }

                        HStack {
                            Spacer()
                            Button {
                                sendDraft()
                            } label: {
                                Text("Send (S)")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(
                                        draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                            ? Color.secondary
                                            : WeChatTheme.green
                                    )
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 6)
                                    .background(
                                        draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                            ? WeChatTheme.searchFieldBackground
                                            : WeChatTheme.searchFieldBackground
                                    )
                                    .cornerRadius(4)
                            }
                            .buttonStyle(.plain)
                            .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .padding(.horizontal, 18)
                        .padding(.bottom, 12)
                        .padding(.top, 2)
                    }
                    .background(WeChatTheme.headerBackground)
                } else {
                    // Distinct WeChat Relay Empty State (branded teal-emerald relay emblem)
                    VStack(spacing: 14) {
                        WeChatRelayLogoView(size: 64)
                            .opacity(0.88)
                        Text("WeChat Relay")
                            .wechatFont(15, weight: .semibold)
                            .foregroundStyle(.primary.opacity(0.75))
                        Text(client.statusMessage)
                            .wechatFont(12)
                            .foregroundStyle(.secondary.opacity(0.75))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(WeChatTheme.chatCanvas)
                }
            }

            // Official Slide-Over Right-Side Chat Info Drawer
            if showInfoDrawer, client.activeChat != nil {
                Rectangle()
                    .fill(WeChatTheme.divider)
                    .frame(width: 1)
                ChatInfoDrawerView(client: client, isPresented: $showInfoDrawer)
                    .frame(width: 280)
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeInOut(duration: 0.16), value: showInfoDrawer)
        .onChange(of: client.activeChat) { oldChat, newChat in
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
        .sheet(isPresented: $showForwardSheet) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(forwardTargetMessages.count > 1
                        ? "Forward \(forwardTargetMessages.count) Messages"
                        : "Forward Message")
                        .font(.headline)
                    Spacer()
                    if !forwardSelectedChats.isEmpty {
                        Text("\(forwardSelectedChats.count) selected")
                            .font(.caption)
                            .foregroundStyle(WeChatTheme.green)
                    }
                }

                if let first = forwardTargetMessages.first {
                    Text(forwardTargetMessages.count > 1
                        ? "\(first.text) (+\(forwardTargetMessages.count - 1) more)"
                        : first.text)
                        .font(.caption)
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
                    TextField("Search chats or contacts...", text: $forwardSearch)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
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
                                        .font(.system(size: 13))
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
                        }
                    }
                }
                .frame(height: 200)

                TextField("Or type recipient names (comma-separated)", text: $forwardManualInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))

                HStack {
                    Button("Cancel") {
                        showForwardSheet = false
                        forwardTargetMessages = []
                    }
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
                    .tint(WeChatTheme.green)
                    .disabled(forwardSelectedChats.isEmpty && forwardManualInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(20)
            .frame(minWidth: 400, idealWidth: 420, minHeight: 380)
        }
        .sheet(isPresented: Binding(
            get: { lightboxImage != nil },
            set: { if !$0 { lightboxImage = nil } }
        )) {
            if let img = lightboxImage {
                VStack(spacing: 0) {
                    HStack {
                        Text("Image Preview")
                            .font(.headline)
                        Spacer()
                        Button("Close") { lightboxImage = nil }
                    }
                    .padding(12)
                    Divider()
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(minWidth: 420, maxWidth: 820, minHeight: 320, maxHeight: 680)
                        .padding(12)
                }
            }
        }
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

    @ViewBuilder
    private func messageCanvasView(chatName: String) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    Button {
                        Task { await client.loadMessages(chatName: chatName, appendOlder: true) }
                    } label: {
                        Text("View More Messages")
                            .font(.system(size: 11.5))
                            .foregroundStyle(WeChatTheme.linkBlue)
                    }
                    .buttonStyle(.borderless)
                    .padding(.top, 4)

                    ForEach(client.messages) { msg in
                        messageRowView(msg: msg, chatName: chatName)
                            .id(msg.id)
                    }

                    ForEach(client.pendingMessages.filter { $0.chatName == chatName }) { pending in
                        PendingMessageRow(
                            pending: pending,
                            onRetry: { Task { await client.retryPendingMessage(pending) } },
                            onDismiss: { client.dismissPendingMessage(pending) }
                        )
                        .id(pending.id)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .background(WeChatTheme.chatCanvas)
            .onChange(of: client.messages.last?.id) { _, lastId in
                if let lastId {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func messageRowView(msg: ChatMessage, chatName: String) -> some View {
        MessageBubbleRow(
            msg: msg,
            chatName: chatName,
            client: client,
            audioPlayer: audioPlayer,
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
            onDelete: { Task { await client.deleteMessage(msg) } }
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

    var body: some View {
        if msg.sender == "SYSTEM" {
            Text(msg.text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.10))
                .cornerRadius(4)
                .frame(maxWidth: .infinity)
        } else {
            let isSelf = msg.sender == "SELF"
            VStack(spacing: 6) {
                if let t = msg.time, !t.isEmpty {
                    Text(t)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary.opacity(0.75))
                        .padding(.vertical, 2)
                }

                HStack(alignment: .top, spacing: 8) {
                    if isSelectMode {
                        Button(action: onToggleSelect) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 16))
                                .foregroundStyle(isSelected ? WeChatTheme.green : .secondary)
                                .padding(.top, 8)
                        }
                        .buttonStyle(.plain)
                    }

                    if isSelf {
                        Spacer(minLength: 44)
                    } else {
                        WeChatAvatar(name: msg.sender_name ?? chatName, size: 34, cornerRadius: 4)
                    }

                    VStack(alignment: isSelf ? .trailing : .leading, spacing: 4) {
                        if !isSelf, let senderName = msg.sender_name, !senderName.isEmpty, senderName != chatName {
                            Text(senderName)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 8)
                        }

                        bubbleContent(isSelf: isSelf)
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
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(.primary)
                                                .textSelection(.enabled)
                                        }
                                    }
                                }
                                .padding(.top, 4)
                            } label: {
                                Label("Chat History (\(fwd.count) messages)", systemImage: "doc.on.doc")
                                    .font(.system(size: 11.5, weight: .medium))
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
                                .font(.system(size: 11))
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
                        WeChatAvatar(name: "Me", size: 34, cornerRadius: 4, customColor: WeChatTheme.green)
                    } else {
                        Spacer(minLength: 44)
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
                .wechatFont(13.5)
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
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                        Text(isOpeningLink ? "Opening link..." : "Click to open link")
                            .font(.system(size: 11))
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
            .frame(minWidth: 180, idealWidth: 248, maxWidth: 264, alignment: .leading)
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
                        .font(.system(size: 12.5))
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
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: bubbleWidth)
            .padding(.leading, isSelf ? 12 : 18)
            .padding(.trailing, isSelf ? 18 : 12)
            .padding(.vertical, 9)
            .background(
                WeChatBubbleShape(isSelf: isSelf)
                    .fill(isSelf ? WeChatTheme.selfBubble : WeChatTheme.otherBubble)
            )
            .contentShape(Rectangle())
            .onTapGesture {
                Task {
                    if let url = await client.fetchAndCacheMedia(for: msg, chatName: chatName) {
                        audioPlayer.play(url: url, messageId: msg.id)
                    }
                }
            }

            HStack(spacing: 6) {
                Button("转文字") { onTranscribe() }
                    .font(.system(size: 10.5))
                    .buttonStyle(.borderless)
                    .foregroundStyle(WeChatTheme.linkBlue)
                if isPlaying {
                    Text("Playing…")
                        .font(.system(size: 10.5))
                        .foregroundStyle(WeChatTheme.green)
                }
            }
            .padding(isSelf ? .trailing : .leading, 8)

            // If voice was transcribed and has text beyond duration
            if msg.voice_transcribed == true && msg.text.count > 4 {
                Text(msg.text)
                    .font(.system(size: 12.5))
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
                    .onTapGesture { onOpenImage(img) }
            } else {
                HStack(spacing: 10) {
                    if isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: isSticker ? "face.smiling" : "photo.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(WeChatTheme.green)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isSticker ? "Sticker" : "Image")
                            .font(.system(size: 12.5, weight: .medium))
                        Text(isLoading ? "Loading from WeChat…" : "Click to load inline")
                            .font(.system(size: 11))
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
                .onTapGesture {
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
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(isVideo ? "WeChat Video · Click to open" : "WeChat File · Click to download")
                    .font(.system(size: 10.5))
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
        .frame(minWidth: 180, idealWidth: 230, maxWidth: 248)
        .padding(11)
        .background(WeChatTheme.surface)
        .cornerRadius(5)
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(WeChatTheme.divider, lineWidth: 1)
        )
        .onTapGesture { onDownloadMedia() }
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
                TextField("Search chat history in \(chatName)…", text: $query)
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
                    .foregroundStyle(category == key ? WeChatTheme.green : .secondary)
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
                        Text("Enter a keyword or choose a category to search chat history.")
                            .font(.caption)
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
        Task {
            defer { isSearching = false }
            let res = await client.invoke(tool: "search_chat_history", args: [
                "chat_name": chatName,
                "category": category,
                "query": query,
                "limit": 30
            ])
            if let raw = res["hits"],
               let d = try? JSONSerialization.data(withJSONObject: raw),
               let parsed = try? JSONDecoder().decode([SearchHit].self, from: d) {
                results = parsed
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
                }

                // Member Avatar Grid (just like official WeChat's right drawer)
                if let name = client.activeChat {
                    HStack(spacing: 12) {
                        VStack(spacing: 4) {
                            WeChatAvatar(name: name, size: 42, cornerRadius: 4)
                            Text(name)
                                .font(.system(size: 10.5))
                                .lineLimit(1)
                                .frame(width: 48)
                        }
                        Spacer()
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
                                .font(.system(size: 11.5))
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
                            Task {
                                _ = await client.invoke(tool: "edit_contact_info", args: [
                                    "chat_name": chat,
                                    "remark": newRemark
                                ])
                                newRemark = ""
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
                            Task {
                                _ = await client.invoke(tool: "manage_group_chat", args: [
                                    "chat_name": chat,
                                    "action": "rename_group",
                                    "new_name": newGroupName,
                                    "confirm": true
                                ])
                                newGroupName = ""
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
                            Task {
                                _ = await client.invoke(tool: "manage_group_chat", args: [
                                    "chat_name": chat,
                                    "action": "invite_members",
                                    "members": [memberInput],
                                    "confirm": true
                                ])
                                memberInput = ""
                            }
                        }
                        .controlSize(.small)
                        .fixedSize()
                        Button("-") {
                            guard let chat = client.activeChat, !memberInput.isEmpty else { return }
                            Task {
                                _ = await client.invoke(tool: "manage_group_chat", args: [
                                    "chat_name": chat,
                                    "action": "remove_members",
                                    "members": [memberInput],
                                    "confirm": true
                                ])
                                memberInput = ""
                            }
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }

                    HStack(spacing: 6) {
                        TextField("Group notice…", text: $newNotice)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button("Post") {
                            guard let chat = client.activeChat, !newNotice.isEmpty else { return }
                            Task {
                                _ = await client.invoke(tool: "manage_group_chat", args: [
                                    "chat_name": chat,
                                    "action": "edit_notice",
                                    "notice": newNotice,
                                    "confirm": true
                                ])
                                newNotice = ""
                            }
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }

                    HStack(spacing: 6) {
                        TextField("Group remark (private)...", text: $newGroupRemark)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button("Save") {
                            guard let chat = client.activeChat, !newGroupRemark.isEmpty else { return }
                            let remark = newGroupRemark
                            Task {
                                _ = await client.invoke(tool: "edit_group_chat_info", args: [
                                    "chat_name": chat,
                                    "group_remark": remark
                                ])
                                newGroupRemark = ""
                            }
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }

                    HStack(spacing: 6) {
                        TextField("My alias in group...", text: $newMyAliasInGroup)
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
                        guard let chat = client.activeChat else { return }
                        Task { _ = await client.invoke(tool: "manage_group_chat", args: ["chat_name": chat, "action": "leave_group", "confirm": true]) }
                    } label: {
                        Text("Delete & Leave")
                            .font(.system(size: 12))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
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
                            .help("\(preset.label) \(preset.code)")
                        }
                    }
                } else {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 8) {
                        ForEach(1...15, id: \.self) { idx in
                            Button {
                                Task { await client.sendSticker(favoriteIndex: idx) }
                                isPresented = false
                            } label: {
                                VStack(spacing: 2) {
                                    Image(systemName: "sparkles.rectangle.stack")
                                        .font(.system(size: 17))
                                        .foregroundStyle(WeChatTheme.green)
                                    Text("#\(idx)").font(.caption2)
                                }
                                .frame(width: 48, height: 48)
                                .background(WeChatTheme.subtleSurface)
                                .cornerRadius(6)
                            }
                            .buttonStyle(.plain)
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
                Label("Send Custom Sticker (GIF / PNG / WebP)", systemImage: "photo.badge.plus")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(WeChatTheme.green)
        }
        .padding(14)
        .frame(width: 320)
    }
}

// MARK: - Quick Sheets Triggered by "+" Button

struct QuickCreateGroupSheet: View {
    @ObservedObject var client: WeChatRelayClient
    @Binding var isPresented: Bool
    @State private var groupName = ""
    @State private var membersText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Start Group Chat").font(.headline)
            TextField("Group Name (optional)", text: $groupName)
                .textFieldStyle(.roundedBorder)
            TextField("Member names (comma-separated, 2+)", text: $membersText)
                .textFieldStyle(.roundedBorder)
            HStack {
                Button("Cancel") { isPresented = false }
                Spacer()
                Button("Create") {
                    let members = membersText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    guard members.count >= 2 else { return }
                    Task {
                        var args: [String: Any] = ["members": members, "confirm": true]
                        if !groupName.isEmpty { args["group_name"] = groupName }
                        _ = await client.invoke(tool: "create_group_chat", args: args)
                        isPresented = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(WeChatTheme.green)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

struct QuickAddContactSheet: View {
    @ObservedObject var client: WeChatRelayClient
    @Binding var isPresented: Bool
    @State private var wechatId = ""
    @State private var greeting = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Contacts").font(.headline)
            TextField("WeChat ID or Phone Number", text: $wechatId)
                .textFieldStyle(.roundedBorder)
            TextField("Greeting message (optional)", text: $greeting)
                .textFieldStyle(.roundedBorder)
            HStack {
                Button("Cancel") { isPresented = false }
                Spacer()
                Button("Send Request") {
                    guard !wechatId.isEmpty else { return }
                    Task {
                        _ = await client.invoke(tool: "add_contact_by_wechat_id", args: [
                            "wechat_id": wechatId,
                            "greeting": greeting,
                            "confirm": true
                        ])
                        isPresented = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(WeChatTheme.green)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

private struct PendingMessageRow: View {
    let pending: PendingOutgoingMessage
    let onRetry: () -> Void
    let onDismiss: () -> Void

    private var isSending: Bool { pending.status == .sending }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Spacer(minLength: 60)
            switch pending.status {
            case .sending:
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
            case .failed(let err):
                HStack(spacing: 4) {
                    Button(action: onRetry) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(WeChatTheme.badgeRed)
                    }
                    .buttonStyle(.borderless)
                    .help("Send failed: \(err) — Click to retry")

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Dismiss failed message")
                }
            }
            Text(pending.text)
                .font(.system(size: 13.5))
                .foregroundStyle(Color.black.opacity(0.88))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(WeChatTheme.selfBubble.opacity(isSending ? 0.72 : 0.9))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            WeChatAvatar(name: "Me", size: 34, cornerRadius: 4, customColor: WeChatTheme.green)
        }
    }
}
