import AppKit
import SwiftUI

// MARK: - Official macOS WeChat 4.x Contacts Tab (2-Pane Profile Layout)

enum ContactPaneSelection: Hashable {
    case newFriends
    case addContact
    case createGroup
    case contact(ContactEntry)
}

struct ContactsTabView: View {
    @ObservedObject var client: WeChatRelayClient
    @Binding var selectedTab: AppTab
    @State private var query = ""
    @State private var selection: ContactPaneSelection? = .newFriends
    @State private var confirmingBlock = false
    @State private var addWechatId = ""
    @State private var addGreeting = ""
    @State private var newGroupMembers = ""
    @State private var newGroupName = ""

    private var filteredContacts: [ContactEntry] {
        if query.isEmpty { return client.contacts }
        let q = query.lowercased()
        return client.contacts.filter {
            $0.name.lowercased().contains(q)
                || ($0.wechat_id?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        HSplitView {
            // Left Pane: Search + New Friends + Actions + Contacts List
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                            .font(.system(size: 12))
                        TextField("Search", text: $query)
                            .accessibilityLabel("Search contacts")
                            .textFieldStyle(.plain)
                            .wechatFont(13)
                            .onSubmit { Task { await client.loadContacts(query: query) } }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(WeChatTheme.searchFieldBackground)
                    .cornerRadius(4)

                    Button {
                        selection = .addContact
                    } label: {
                        Image(systemName: "person.badge.plus")
                            .font(.system(size: 12))
                            .foregroundStyle(.primary.opacity(0.75))
                            .frame(width: 26, height: 26)
                            .background(WeChatTheme.searchFieldBackground)
                            .cornerRadius(4)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Add Contacts")
                    .help("Add Contacts")
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 52)
                .background(WeChatTheme.sidebarBackground)

                Rectangle().fill(WeChatTheme.divider).frame(height: 1)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        sectionHeader("Contacts")
                        contactActionRow(
                            icon: "person.badge.plus",
                            iconBg: Color.orange,
                            title: "Requests",
                            badge: client.friendRequests.count,
                            isSelected: selection == .newFriends
                        ) {
                            selection = .newFriends
                        }

                        sectionHeader("Quick Actions")
                        contactActionRow(
                            icon: "person.2.fill",
                            iconBg: WeChatTheme.green,
                            title: "New Group",
                            badge: 0,
                            isSelected: selection == .createGroup
                        ) {
                            selection = .createGroup
                        }
                        contactActionRow(
                            icon: "magnifyingglass.circle.fill",
                            iconBg: Color.blue,
                            title: "Add Contact",
                            badge: 0,
                            isSelected: selection == .addContact
                        ) {
                            selection = .addContact
                        }

                        sectionHeader("People (\(filteredContacts.count))")
                        if filteredContacts.isEmpty {
                            HStack {
                                Text("No contacts loaded yet.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Sync") {
                                    Task { await client.loadContacts(query: query) }
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                                .foregroundStyle(WeChatTheme.actionText)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                        } else {
                            ForEach(filteredContacts) { contact in
                                HStack(spacing: 10) {
                                    WeChatAvatar(name: contact.name, size: 34, cornerRadius: 4)
                                    Text(contact.name)
                                        .wechatFont(13)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(
                                    selection == .contact(contact)
                                        ? WeChatTheme.selectedRow
                                        : Color.clear
                                )
                                .contentShape(Rectangle())
                                .actionButton(contact.name) { selection = .contact(contact) }
                                .accessibilityAddTraits(selection == .contact(contact) ? .isSelected : [])
                            }
                        }
                    }
                }
                .background(WeChatTheme.sidebarBackground)
            }
            .frame(minWidth: 225, idealWidth: 260, maxWidth: 360)

            // Right Pane: Official Contact Profile Card or Action Form
            ZStack {
                WeChatTheme.chatCanvas.ignoresSafeArea()
                switch selection {
                case .contact(let contact):
                    contactProfileCard(client.contacts.first { $0.id == contact.id } ?? contact)
                case .newFriends:
                    newFriendsPane
                case .addContact:
                    actionPane(.add, target: $addWechatId, detail: $addGreeting)
                case .createGroup:
                    actionPane(.group, target: $newGroupMembers, detail: $newGroupName)
                case nil:
                    VStack(spacing: 12) {
                        Image(systemName: "person.2.fill")
                            .font(.system(size: 48))
                            .foregroundStyle(.secondary.opacity(0.18))
                        Text("Select a contact to view profile")
                            .wechatFont(12.5)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
        }
        .onAppear {
            Task {
                await client.loadContacts()
                await client.loadFriendRequests()
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .wechatFont(12, weight: .medium)
            .accessibilityAddTraits(.isHeader)
            .foregroundStyle(WeChatTheme.metadata)
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 4)
    }

    private func contactActionRow(
        icon: String,
        iconBg: Color,
        title: String,
        badge: Int,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(iconBg)
                    .frame(width: 34, height: 34)
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundStyle(.white)
            }
            Text(title)
                .wechatFont(13)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 0)
            if badge > 0 {
                Text("\(badge)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(WeChatTheme.badgeRed)
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isSelected ? WeChatTheme.selectedRow : Color.clear)
        .contentShape(Rectangle())
        .actionButton(title, action: action)
        .accessibilityValue(badge > 0 ? "\(badge) new" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func contactProfileCard(_ contact: ContactEntry) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 20) {
                // Header: 64×64 Avatar + Name + WeChat ID
                HStack(spacing: 16) {
                    WeChatAvatar(name: contact.name, size: 64, cornerRadius: 6)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(contact.name)
                            .wechatFont(20, weight: .semibold)
                        if let wid = contact.wechat_id, !wid.isEmpty {
                            Text("WeChat ID: \(wid)")
                                .wechatFont(13)
                                .foregroundStyle(.secondary)
                        }
                        if !contact.section.isEmpty {
                            Text("Section: \(contact.section)")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }

                Divider()

                // Action Row: Star / Block
                HStack(spacing: 12) {
                    Button {
                        Task {
                            _ = await client.invoke(tool: "manage_contact", args: [
                                "chat_name": contact.name,
                                "action": contact.is_starred ? "unstar" : "star",
                                "confirm": true
                            ])
                            await client.loadContacts()
                        }
                    } label: {
                        Label(
                            contact.is_starred ? "Unstar" : "Star",
                            systemImage: contact.is_starred ? "star.slash" : "star"
                        )
                    }
                    .buttonStyle(.bordered)

                    Button(role: .destructive) {
                        confirmingBlock = true
                    } label: {
                        Label("Block", systemImage: "hand.raised")
                    }
                    .buttonStyle(.bordered)
                    .confirmationDialog("Block this contact?", isPresented: $confirmingBlock) {
                        Button("Block \(contact.name)", role: .destructive) {
                            Task {
                                _ = await client.invoke(tool: "manage_contact", args: [
                                    "chat_name": contact.name,
                                    "action": "block",
                                    "confirm": true
                                ])
                                await client.loadContacts()
                            }
                        }
                    }
                }

                Divider()

                // Official Big Green "Messages" Button
                HStack {
                    Spacer()
                    Button {
                        selectedTab = .chats
                        Task { await client.selectChat(contact.name) }
                    } label: {
                        Text("Messages")
                            .wechatFont(14, weight: .medium)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .padding(.vertical, 3)
                            .background(WeChatTheme.chatSelection)
                            .cornerRadius(4)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.top, 8)
            }
                .padding(16)
                .frame(maxWidth: 480)
                .background(WeChatTheme.surface)
                .cornerRadius(8)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(WeChatTheme.divider, lineWidth: 1)
                )
                .padding(16)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var newFriendsPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Friend Requests")
                    .wechatFont(16, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Refresh") {
                    Task { await client.loadFriendRequests() }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(WeChatTheme.actionText)
                .font(.system(size: 14))
                .fixedSize()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(minHeight: 52)
            .background(WeChatTheme.headerBackground)

            Rectangle().fill(WeChatTheme.divider).frame(height: 1)

            if client.friendRequests.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "person.badge.clock")
                        .font(.system(size: 38))
                        .foregroundStyle(.secondary.opacity(0.35))
                    Text("No pending friend requests")
                        .wechatFont(13)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(client.friendRequests) { req in
                            HStack(alignment: .top, spacing: 12) {
                                WeChatAvatar(name: req.name, size: 42, cornerRadius: 6)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(req.name).wechatFont(15, weight: .semibold)
                                    if let msg = req.message, !msg.isEmpty {
                                        Text(msg).wechatFont(13).foregroundStyle(WeChatTheme.metadata)
                                    }
                                    HStack(spacing: 8) {
                                        Button("Ignore") {
                                            Task {
                                                _ = await client.invoke(tool: "handle_friend_request", args: [
                                                    "name": req.name,
                                                    "action": "ignore",
                                                    "confirm": true
                                                ])
                                                await client.loadFriendRequests()
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)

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
                                        .tint(WeChatTheme.chatSelection)
                                        .controlSize(.small)
                                    }
                                    .font(.system(size: 14))
                                    .padding(.top, 4)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 24)
                            .padding(.vertical, 12)
                            Divider().padding(.leading, 78)
                        }
                    }
                }
            }
        }
    }

    private func actionPane(_ action: ContactAction, target: Binding<String>, detail: Binding<String>) -> some View {
        ScrollView {
            ContactForm(client: client, action: action, target: target, detail: detail)
                .frame(maxWidth: 460)
                .background(WeChatTheme.surface, in: RoundedRectangle(cornerRadius: 12))
                .padding(16)
                .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Official macOS WeChat 4.x Moments Tab (朋友圈)

struct MomentsTabView: View {
    @ObservedObject var client: WeChatRelayClient
    @State private var showComposerSheet = false
    @State private var postContent = ""
    @State private var posting = false
    @State private var uploads = 0
    @State private var postError: String?
    @State private var uploadedMediaPaths: [String] = []
    @State private var activeCommentMomentId: String? = nil
    @State private var commentDraft = ""

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack {
                Text("Moments")
                    .wechatFont(17, weight: .medium)
                Spacer()
                Button {
                    Task { await client.loadMoments() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .wechatFont(15)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Refresh Moments")
                .help("Refresh Moments")

                Button {
                    showComposerSheet = true
                } label: {
                    Label("New Post", systemImage: "square.and.pencil")
                        .foregroundStyle(WeChatTheme.actionText)
                        .frame(minHeight: 28)
                }
                .buttonStyle(.borderless)
                .padding(.leading, 10)
                .accessibilityLabel("Post a Moment")
                .help("Post a Moment")
            }
            .padding(.horizontal, 20)
            .frame(minHeight: 52)
            .background(WeChatTheme.headerBackground)

            Rectangle().fill(WeChatTheme.divider).frame(height: 1)

            ScrollView {
                VStack(spacing: 0) {
                    // Keep the feed visible even in short windows.
                    // Feed Cards
                    if client.moments.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "camera.aperture")
                                .font(.system(size: 36))
                                .foregroundStyle(.secondary.opacity(0.3))
                            Text("No Moments loaded yet")
                                .wechatFont(13)
                                .foregroundStyle(.secondary)
                            Button("Load Moments") {
                                Task { await client.loadMoments() }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(WeChatTheme.chatSelection)
                        }
                        .padding(.vertical, 60)
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(client.moments) { item in
                                momentCard(item)
                                Divider().padding(.horizontal, 24)
                            }
                        }
                        .frame(maxWidth: 660)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .background(WeChatTheme.surface)
        }
        .onAppear { Task { await client.loadMoments() } }
        .sheet(isPresented: $showComposerSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Post to Moments").wechatFont(17, weight: .semibold)
                if let postError {
                    Text(postError).foregroundStyle(WeChatTheme.metadata).lineLimit(3).help(postError)
                }
                if uploads > 0 { ProgressView("Uploading media…") }
                TextEditor(text: $postContent)
                    .accessibilityLabel("Moment text")
                    .wechatFont(15)
                    .frame(height: 110)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(WeChatTheme.divider, lineWidth: 1)
                    )
                HStack {
                    Button {
                        let panel = NSOpenPanel()
                        panel.allowsMultipleSelection = true
                        panel.allowedContentTypes = [.image, .movie]
                        if panel.runModal() == .OK {
                            for url in panel.urls {
                                uploads += 1
                                Task {
                                    defer { uploads -= 1 }
                                    if let up = await client.uploadFile(url: url), let p = up.path {
                                        uploadedMediaPaths.append(p)
                                    } else {
                                        postError = "Couldn’t attach \(url.lastPathComponent)."
                                    }
                                }
                            }
                        }
                    } label: {
                        Label("Media (\(uploadedMediaPaths.count))", systemImage: "photo.on.rectangle")
                    }
                    Spacer()
                    Button("Cancel") { showComposerSheet = false }
                        .keyboardShortcut(.cancelAction)
                    Button("Post") {
                        posting = true
                        postError = nil
                        Task {
                            defer { posting = false }
                            let result = await client.invoke(tool: "publish_moment", args: [
                                "content": postContent,
                                "media_paths": uploadedMediaPaths,
                                "publish": true
                            ])
                            guard result["ok"] as? Bool == true else {
                                postError = result["error"] as? String ?? "Couldn’t confirm publication. Check Moments before retrying."
                                return
                            }
                            postContent = ""
                            uploadedMediaPaths = []
                            showComposerSheet = false
                            await client.loadMoments()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(WeChatTheme.chatSelection)
                    .disabled(uploads > 0 || (postContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && uploadedMediaPaths.isEmpty))
                }
            }
            .padding(20)
            .frame(width: 440)
            .disabled(posting)
            .interactiveDismissDisabled(posting)
        }
    }

    private func momentCard(_ item: MomentItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            WeChatAvatar(name: item.author, size: 40, cornerRadius: 4)

            VStack(alignment: .leading, spacing: 8) {
                Text(item.author)
                    .wechatFont(15, weight: .semibold)
                    .foregroundStyle(WeChatTheme.linkBlue)

                Text(item.text)
                    .wechatFont(15)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)

                if item.media_count > 0 {
                    Label("\(item.media_count) photo\(item.media_count == 1 ? "" : "s") / media", systemImage: "photo.on.rectangle")
                        .wechatFont(12)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(WeChatTheme.subtleSurface)
                        .cornerRadius(4)
                }

                HStack {
                    Text(item.time ?? "")
                        .wechatFont(12)
                        .foregroundStyle(.secondary)
                    Spacer()
                    HStack(spacing: 12) {
                        Button {
                            Task {
                                _ = await client.invoke(tool: "interact_moment", args: [
                                    "action": "like",
                                    "author": item.author,
                                    "query": String(item.text.prefix(24)),
                                    "confirm": true
                                ])
                            }
                        } label: {
                            Label("Like", systemImage: "heart")
                                .wechatFont(12)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(WeChatTheme.linkBlue)

                        Button {
                            activeCommentMomentId = (activeCommentMomentId == item.id) ? nil : item.id
                        } label: {
                            Label("Comment", systemImage: "bubble.right")
                                .wechatFont(12)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(WeChatTheme.linkBlue)
                    }
                }

                // Likes & Comments Feed (Official WeChat Moments style)
                if !item.likes.isEmpty || !item.comments.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        if !item.likes.isEmpty {
                            HStack(alignment: .top, spacing: 5) {
                                Image(systemName: "heart")
                                    .font(.system(size: 11))
                                    .foregroundStyle(WeChatTheme.linkBlue)
                                    .padding(.top, 2)
                                Text(item.likes.joined(separator: ", "))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(WeChatTheme.linkBlue)
                            }
                        }
                        if !item.likes.isEmpty && !item.comments.isEmpty {
                            Divider()
                        }
                        ForEach(item.comments) { comment in
                            let attribution = comment.reply_to.map { "\(comment.author) replied to \($0)" } ?? comment.author
                            Text("\(Text(attribution).fontWeight(.semibold).foregroundColor(WeChatTheme.linkBlue)): \(comment.text)")
                                .wechatFont(13)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(WeChatTheme.subtleSurface)
                    .cornerRadius(4)
                }

                // Inline comment composer
                if activeCommentMomentId == item.id {
                    HStack(spacing: 8) {
                        TextField("Write a comment…", text: $commentDraft)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button("Send") {
                            guard !commentDraft.isEmpty else { return }
                            let txt = commentDraft
                            commentDraft = ""
                            activeCommentMomentId = nil
                            Task {
                                _ = await client.invoke(tool: "interact_moment", args: [
                                    "action": "comment",
                                    "author": item.author,
                                    "query": String(item.text.prefix(24)),
                                    "comment_text": txt,
                                    "confirm": true
                                ])
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(WeChatTheme.chatSelection)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }
}

// MARK: - Official macOS WeChat 4.x Favorites Tab (收藏)

struct FavoritesTabView: View {
    @ObservedObject var client: WeChatRelayClient
    @State private var query = ""
    @State private var selectedCategory = "All"

    private let categories = ["All", "Links", "Files", "Media", "Notes"]

    private var filteredFavorites: [FavoriteItem] {
        client.favorites.filter { fav in
            let matchesQuery = query.isEmpty
                || fav.title.lowercased().contains(query.lowercased())
                || (fav.source?.lowercased().contains(query.lowercased()) ?? false)
            if selectedCategory == "All" { return matchesQuery }
            let t = (fav.item_type ?? "").lowercased()
            switch selectedCategory {
            case "Links": return matchesQuery && t.contains("link")
            case "Files": return matchesQuery && t.contains("file")
            case "Media": return matchesQuery && (t.contains("image") || t.contains("video"))
            case "Notes": return matchesQuery && (t.contains("note") || t.contains("text"))
            default: return matchesQuery
            }
        }
    }

    var body: some View {
        HSplitView {
            // Left Category Rail
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 12))
                    TextField("Search", text: $query)
                        .accessibilityLabel("Search favorites")
                        .textFieldStyle(.plain)
                        .wechatFont(13)
                        .onSubmit { Task { await client.loadFavorites(query: query) } }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(WeChatTheme.searchFieldBackground)
                .cornerRadius(4)
                .padding(.horizontal, 12)
                .frame(minHeight: 52)
                .background(WeChatTheme.sidebarBackground)

                Rectangle().fill(WeChatTheme.divider).frame(height: 1)

                List(categories, id: \.self, selection: $selectedCategory) { cat in
                    HStack(spacing: 10) {
                        Image(systemName: iconForCategory(cat))
                            .font(.system(size: 13))
                            .foregroundStyle(selectedCategory == cat ? WeChatTheme.actionText : WeChatTheme.metadata)
                            .frame(width: 18)
                        Text(cat)
                            .foregroundStyle(.primary)
                            .wechatFont(14)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(WeChatTheme.sidebarBackground)
            }
            .frame(minWidth: 200, idealWidth: 240, maxWidth: 360)

            // Right Favorites Cards
            VStack(spacing: 0) {
                HStack {
                    Text(selectedCategory == "All" ? "All Favorites" : selectedCategory)
                        .wechatFont(17, weight: .medium)
                    Spacer()
                    Button("Refresh") {
                        Task { await client.loadFavorites(query: query) }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(WeChatTheme.actionText)
                }
                .padding(.horizontal, 20)
                .frame(minHeight: 52)
                .background(WeChatTheme.headerBackground)

                Rectangle().fill(WeChatTheme.divider).frame(height: 1)

                if filteredFavorites.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "cube.box")
                            .font(.system(size: 38))
                            .foregroundStyle(.secondary.opacity(0.3))
                        Text(!query.isEmpty ? "No matching favorites" : selectedCategory == "All" ? "No favorites yet" : "Nothing saved in \(selectedCategory)")
                            .wechatFont(13)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(WeChatTheme.metadata)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(WeChatTheme.chatCanvas)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(filteredFavorites) { fav in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(fav.title)
                                        .wechatFont(15)
                                        .foregroundStyle(.primary)
                                        .textSelection(.enabled)
                                    HStack {
                                        if let src = fav.source {
                                            Text(src).wechatFont(12).foregroundStyle(WeChatTheme.metadata)
                                        }
                                        Spacer()
                                        if let t = fav.time {
                                            Text(t).wechatFont(12).foregroundStyle(WeChatTheme.metadata)
                                        }
                                    }
                                }
                                .padding(14)
                                .background(WeChatTheme.surface)
                                .cornerRadius(6)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(WeChatTheme.divider, lineWidth: 1)
                                )
                            }
                        }
                        .padding(18)
                    }
                    .background(WeChatTheme.chatCanvas)
                }
            }
            .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
        }
        .onAppear { Task { await client.loadFavorites() } }
    }

    private func iconForCategory(_ cat: String) -> String {
        switch cat {
        case "All": return "square.grid.2x2"
        case "Links": return "link"
        case "Files": return "doc"
        case "Media": return "photo"
        case "Notes": return "note.text"
        default: return "star"
        }
    }
}

// MARK: - Official Global Search Tab (Instant SQLite Cache + Live WeChat Search)

struct GlobalSearchTabView: View {
    @ObservedObject var client: WeChatRelayClient
    @Binding var selectedTab: AppTab
    @State private var query = ""
    @State private var searchMode = 0
    @State private var hits: [SearchHit] = []
    @State private var submitted: String?
    @State private var failed = false
    @State private var requestID: UUID?
    @FocusState private var focused: Bool

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(WeChatTheme.metadata)
            TextField("Search messages", text: $query)
                .wechatFont(14)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit { runSearch() }
            if !query.isEmpty {
                Button {
                    query = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minWidth: 260, maxWidth: .infinity)
        .background(WeChatTheme.searchFieldBackground, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(focused ? Color.accentColor : .clear, lineWidth: 2))
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Picker("Search source", selection: $searchMode) {
                Text("Cached").tag(0)
                Text("Live WeChat").tag(1)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            Spacer(minLength: 0)
            Button("Search") { runSearch() }
                .buttonStyle(.borderedProminent)
                .tint(WeChatTheme.chatSelection)
                .disabled(term.isEmpty || requestID != nil)
                .fixedSize()
        }
    }

    private var guidance: String {
        if failed { return "Check your relay connection and search again." }
        if submitted != nil { return "Try a different keyword or switch the search source." }
        return searchMode == 0
            ? "Search messages saved by the relay."
            : "Search the WeChat app running on your Mac."
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { searchField; controls.fixedSize() }
                VStack(spacing: 10) { searchField; controls }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(WeChatTheme.headerBackground)
            Divider()

            if let _ = requestID {
                ProgressView("Searching…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if hits.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: failed ? "wifi.exclamationmark" : "magnifyingglass")
                        .font(.system(size: 32))
                        .foregroundStyle(WeChatTheme.metadata)
                        .accessibilityHidden(true)
                    Text(failed ? "Search unavailable" : submitted == nil ? "Find a message" : "No results")
                        .wechatFont(17, weight: .semibold)
                        .accessibilityAddTraits(.isHeader)
                    Text(guidance)
                        .wechatFont(13)
                        .foregroundStyle(WeChatTheme.metadata)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(WeChatTheme.chatCanvas)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(hits) { hit in
                            HStack(spacing: 12) {
                                WeChatAvatar(name: hit.chat_name, size: 38, cornerRadius: 4)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(hit.chat_name)
                                            .wechatFont(15, weight: .semibold)
                                        Spacer()
                                        if let t = hit.time {
                                            Text(t).wechatFont(12).foregroundStyle(WeChatTheme.metadata)
                                        }
                                    }
                                    Text(hit.text)
                                        .wechatFont(13)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                            .actionButton("\(hit.chat_name), \(hit.time ?? ""), \(hit.text)") {
                                selectedTab = .chats
                                Task { await client.selectChat(hit.chat_name) }
                            }
                            Divider().padding(.leading, 70)
                        }
                    }
                }
                .background(WeChatTheme.surface)
            }
        }
        .onAppear { focused = true }
        .onChange(of: query) { resetResults() }
        .onChange(of: searchMode) { resetResults() }
        .onChange(of: client.selectedPid) { resetResults() }
        .onChange(of: client.relayURL) { resetResults() }
    }

    private func resetResults() {
        requestID = nil
        submitted = nil
        failed = false
        hits = []
    }

    private func runSearch() {
        guard !term.isEmpty, requestID == nil else { return }
        let id = UUID()
        requestID = id
        let keyword = term
        let cached = searchMode == 0
        Task {
            let results = cached
                ? await client.searchCache(query: keyword)
                : await client.globalSearch(query: keyword)
            guard requestID == id else { return }
            requestID = nil
            submitted = keyword
            failed = results == nil
            hits = results ?? []
        }
    }
}

// MARK: - Official macOS WeChat Settings Tab

struct SettingsTabView: View {
    @ObservedObject var client: WeChatRelayClient
    @ObservedObject private var displaySettings = WeChatDisplaySettings.shared
    @StateObject private var bonjour = DesktopBonjourBrowser()
    @ObservedObject private var lockManager = BiometricLockManager.shared
    @State private var probeResult: String? = nil
    @State private var isProbing = false
    @State private var newProfileName = ""
    @State private var showQRSheet = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                WeChatRelayLogoView(size: 26)
                Text("WeChat Relay Settings")
                    .wechatFont(15.5, weight: .medium)
                Spacer()
            }
            .padding(.horizontal, 20)
            .frame(minHeight: 52)
            .background(WeChatTheme.headerBackground)

            Rectangle().fill(WeChatTheme.divider).frame(height: 1)

            Form {
                Section("Display & Accessibility") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Text Size")
                                .wechatFont(13)
                            Spacer()
                            Text(displaySettings.percentageLabel)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Current text size \(displaySettings.percentageLabel)")
                            Button {
                                displaySettings.zoomOut()
                            } label: {
                                Image(systemName: "minus")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(displaySettings.fontScale <= WeChatDisplaySettings.minScale)
                            .help("Zoom Out (⌘-)")
                            .accessibilityLabel("Zoom Out")

                            Button("100%") {
                                displaySettings.resetZoom()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(displaySettings.fontScale == 1.0)
                            .help("Actual Size (⌘0)")
                            .accessibilityLabel("Reset Text Size to 100 percent")

                            Button {
                                displaySettings.zoomIn()
                            } label: {
                                Image(systemName: "plus")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(displaySettings.fontScale >= WeChatDisplaySettings.maxScale)
                            .help("Zoom In (⌘+)")
                            .accessibilityLabel("Zoom In")
                        }

                        Slider(
                            value: $displaySettings.fontScale,
                            in: WeChatDisplaySettings.minScale...WeChatDisplaySettings.maxScale,
                            step: WeChatDisplaySettings.step
                        )
                        .labelsHidden()
                        .accessibilityLabel("Text Size Scale")
                        .accessibilityValue(displaySettings.percentageLabel)

                        VStack(alignment: .leading, spacing: 8) {
                            Text("⌘+ Larger    ⌘− Smaller    ⌘0 Reset")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text("Preview message")
                                .wechatFont(13.5)
                                .foregroundStyle(Color.black.opacity(0.92))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    WeChatBubbleShape(isSelf: true)
                                        .fill(WeChatTheme.selfBubble)
                                )
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("Relay connection") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Relay URL").wechatFont(13, weight: .medium)
                        TextField("Relay URL", text: $client.relayURL, prompt: Text("https://relay.example.com"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Access token").wechatFont(13, weight: .medium)
                        SecureField("Access token", text: $client.token, prompt: Text("Recommended for remote access"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("TLS fingerprint (optional)").wechatFont(13, weight: .medium)
                        TextField("TLS fingerprint", text: $client.tlsPinnedFingerprint, prompt: Text("SHA-256"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                        Text("For self-signed certificates only.")
                            .foregroundStyle(WeChatTheme.metadata)
                    }
                    Label(client.statusMessage, systemImage: client.isConnected ? "checkmark.circle" : "wifi.slash")
                        .wechatFont(13)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button(isProbing ? "Testing..." : "Test") {
                            isProbing = true
                            Task {
                                let res = await client.testConnection()
                                probeResult = res.detail
                                isProbing = false
                            }
                        }
                        .disabled(isProbing)
                        .fixedSize()
                        Button("Sync") {
                            Task { await client.syncNow(forceRefresh: true) }
                        }
                        .fixedSize()
                        Button("Reconnect") { client.connect(resetSeq: false) }
                            .buttonStyle(.borderedProminent)
                            .tint(WeChatTheme.chatSelection)
                            .fixedSize()
                    }
                    HStack(spacing: 12) {
                        Text("Protocol v\(client.protocolVersion)")
                        Text("Seq #\(client.lastEventSeq)")
                        if let ms = client.latencyMs {
                            Text("RTT \(ms) ms")
                        }
                        Text(client.networkStatus)
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    if let probeResult {
                        Text(probeResult)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                Section("Security") {
                    Toggle("Lock on launch", isOn: $lockManager.requireLockOnLaunch)
                        .wechatFont(13, weight: .medium)
                    Text("Locks WeChat Relay behind Touch ID or your macOS login password when the app opens.")
                        .wechatFont(12)
                        .foregroundStyle(WeChatTheme.metadata)
                    if lockManager.requireLockOnLaunch {
                        Button("Lock Now") {
                            lockManager.isLocked = true
                            lockManager.authenticate()
                        }
                        .controlSize(.small)
                    }
                }

                Section("Nearby relays") {
                    HStack {
                        Text(bonjour.isScanning ? "Looking for relays on your network…" : "Local network relay discovery")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(bonjour.isScanning ? "Stop" : "Scan") {
                            if bonjour.isScanning { bonjour.stop() } else { bonjour.start() }
                        }
                        .controlSize(.small)
                    }
                    if bonjour.discoveredRelays.isEmpty {
                        Text("No LAN relays discovered yet.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(bonjour.discoveredRelays) { relay in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(relay.name)
                                        .font(.system(size: 13, weight: .medium))
                                    Text(relay.url)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Use & Connect") {
                                    client.relayURL = relay.url
                                    client.connect(resetSeq: true)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(WeChatTheme.chatSelection)
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Section("Saved relay profiles") {
                    if client.relayProfiles.isEmpty {
                        Text("Save multiple relay servers to switch in one click.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(client.relayProfiles) { profile in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.name).font(.system(size: 13, weight: .medium))
                                    Text(profile.relayURL).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Connect") {
                                    client.switchToProfile(profile)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Button(role: .destructive) {
                                    client.deleteProfile(profile)
                                } label: {
                                    Image(systemName: "trash")
                                        .accessibilityLabel("Delete profile \(profile.name)")
                                }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                            }
                        }
                    }
                    HStack {
                        TextField("Profile name", text: $newProfileName)
                        Button("Save") {
                            client.saveCurrentProfile(name: newProfileName)
                            newProfileName = ""
                        }
                        .disabled(newProfileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section("Host WeChat Instances (\(client.instances.count))") {
                    if !client.instances.isEmpty {
                        Picker("Target WeChat Instance", selection: Binding(
                            get: { client.selectedPid },
                            set: { client.selectInstance($0) }
                        )) {
                            Text("Auto (Frontmost)").tag(Int32?.none)
                            ForEach(client.instances) { inst in
                                Text("PID \(inst.pid) — \(inst.active_chat ?? inst.title)")
                                    .tag(Int32?.some(inst.pid))
                            }
                        }
                    } else {
                        Text("No WeChat instances detected on host.")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Refresh") {
                            Task { await client.refreshInstances() }
                        }
                        Button("Login Code") {
                            showQRSheet = true
                            Task { await client.fetchLoginQR() }
                        }
                    }
                }

                Section("Message cache") {
                    if let stats = client.cacheStats {
                        LabeledContent("Cached Chats", value: "\(stats.total_chats)")
                        LabeledContent("Cached Messages", value: "\(stats.total_messages)")
                        LabeledContent("Database Path") {
                            Text(stats.db_path)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .multilineTextAlignment(.trailing)
                        }
                    } else {
                        Text("Cache stats unavailable")
                            .foregroundStyle(.secondary)
                    }
                    Button("Refresh Cache Stats") {
                        Task { await client.loadCacheStats() }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
        .background(WeChatTheme.chatCanvas)
        .onAppear {
            Task { await client.loadCacheStats() }
            bonjour.start()
        }
        .onDisappear {
            bonjour.stop()
        }
        .sheet(isPresented: $showQRSheet) {
            VStack(spacing: 14) {
                HStack {
                    Text("Sign in to WeChat")
                        .font(.headline)
                    Spacer()
                }
                if let state = client.loginState {
                    Text(state).foregroundStyle(WeChatTheme.metadata).lineLimit(3).help(state)
                }
                if let img = client.loginQRImage {
                    Text("Scan with WeChat on your phone.").foregroundStyle(WeChatTheme.metadata)
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 320, maxHeight: 300)
                        .accessibilityLabel("WeChat login code. Scan with WeChat on your phone.")
                        .cornerRadius(8)
                } else if client.loadingQR {
                    ProgressView("Getting login code…")
                        .frame(width: 280, height: 220)
                } else {
                    Text("No code available. Open WeChat on the host Mac and try again.")
                        .frame(width: 280, height: 160)
                        .multilineTextAlignment(.center)
                }
                HStack {
                    Button("Refresh QR") {
                        Task { await client.fetchLoginQR() }
                    }
                    .disabled(client.loadingQR)
                    Spacer()
                    Button("Close") { showQRSheet = false }
                        .keyboardShortcut(.cancelAction)
                        .buttonStyle(.borderedProminent)
                        .tint(WeChatTheme.chatSelection)
                }
            }
            .padding(20)
            .frame(width: 420)
        }
    }
}
