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
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5))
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
                    .help("Add Contacts")
                }
                .padding(.horizontal, 12)
                .frame(height: 52)
                .background(WeChatTheme.sidebarBackground)

                Rectangle().fill(WeChatTheme.divider).frame(height: 1)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        sectionHeader("New Friends")
                        contactActionRow(
                            icon: "person.badge.plus",
                            iconBg: Color.orange,
                            title: "New Friends",
                            badge: client.friendRequests.count,
                            isSelected: selection == .newFriends
                        ) {
                            selection = .newFriends
                        }

                        sectionHeader("Quick Actions")
                        contactActionRow(
                            icon: "person.2.fill",
                            iconBg: WeChatTheme.green,
                            title: "Start Group Chat",
                            badge: 0,
                            isSelected: selection == .createGroup
                        ) {
                            selection = .createGroup
                        }
                        contactActionRow(
                            icon: "magnifyingglass.circle.fill",
                            iconBg: Color.blue,
                            title: "Add by WeChat ID / Phone",
                            badge: 0,
                            isSelected: selection == .addContact
                        ) {
                            selection = .addContact
                        }

                        sectionHeader("Contacts (\(filteredContacts.count))")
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
                                .foregroundStyle(WeChatTheme.green)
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
                                .onTapGesture {
                                    selection = .contact(contact)
                                }
                            }
                        }
                    }
                }
                .background(WeChatTheme.sidebarBackground)
            }
            .frame(minWidth: 210, idealWidth: 256, maxWidth: 320)

            // Right Pane: Official Contact Profile Card or Action Form
            ZStack {
                WeChatTheme.chatCanvas.ignoresSafeArea()
                switch selection {
                case .contact(let contact):
                    contactProfileCard(contact)
                case .newFriends:
                    newFriendsPane
                case .addContact:
                    addContactPane
                case .createGroup:
                    createGroupPane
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
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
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
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(iconBg)
                    .frame(width: 34, height: 34)
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundStyle(.white)
            }
            Text(title)
                .font(.system(size: 13))
            Spacer()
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
        .onTapGesture(perform: action)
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
                            .font(.system(size: 20, weight: .semibold))
                        if let wid = contact.wechat_id, !wid.isEmpty {
                            Text("WeChat ID: \(wid)")
                                .font(.system(size: 12.5))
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
                            contact.is_starred ? "Unstar Contact" : "Star Contact",
                            systemImage: contact.is_starred ? "star.slash" : "star"
                        )
                    }
                    .buttonStyle(.bordered)

                    Button(role: .destructive) {
                        Task {
                            _ = await client.invoke(tool: "manage_contact", args: [
                                "chat_name": contact.name,
                                "action": "block",
                                "confirm": true
                            ])
                            await client.loadContacts()
                        }
                    } label: {
                        Label("Block", systemImage: "hand.raised")
                    }
                    .buttonStyle(.bordered)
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
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 160, height: 36)
                            .background(WeChatTheme.green)
                            .cornerRadius(4)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.top, 8)
            }
                .padding(32)
                .frame(maxWidth: 480)
                .background(WeChatTheme.surface)
                .cornerRadius(8)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(WeChatTheme.divider, lineWidth: 1)
                )
                .padding(32)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var newFriendsPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("New Friends")
                    .font(.system(size: 15.5, weight: .medium))
                Spacer()
                Button("Refresh") {
                    Task { await client.loadFriendRequests() }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(WeChatTheme.green)
            }
            .padding(.horizontal, 24)
            .frame(height: 52)
            .background(WeChatTheme.headerBackground)

            Rectangle().fill(WeChatTheme.divider).frame(height: 1)

            if client.friendRequests.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "person.badge.clock")
                        .font(.system(size: 38))
                        .foregroundStyle(.secondary.opacity(0.35))
                    Text("No pending friend requests")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(client.friendRequests) { req in
                            HStack(spacing: 12) {
                                WeChatAvatar(name: req.name, size: 42, cornerRadius: 4)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(req.name).font(.system(size: 13.5, weight: .medium))
                                    if let msg = req.message, !msg.isEmpty {
                                        Text(msg).font(.system(size: 12)).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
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
                                    .tint(WeChatTheme.green)
                                    .controlSize(.small)
                                }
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

    private var addContactPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Add Contact by WeChat ID / Phone")
                    .font(.system(size: 16, weight: .semibold))
                TextField("WeChat ID or phone number", text: $addWechatId)
                    .textFieldStyle(.roundedBorder)
                TextField("Greeting message (optional)", text: $addGreeting)
                    .textFieldStyle(.roundedBorder)
                Button("Send Friend Request") {
                    guard !addWechatId.isEmpty else { return }
                    Task {
                        _ = await client.invoke(tool: "add_contact_by_wechat_id", args: [
                            "wechat_id": addWechatId,
                            "greeting": addGreeting,
                            "confirm": true
                        ])
                        addWechatId = ""
                        addGreeting = ""
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(WeChatTheme.green)
            }
            .padding(28)
            .frame(maxWidth: 440)
            .background(WeChatTheme.surface)
            .cornerRadius(8)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(WeChatTheme.divider, lineWidth: 1))
            .padding(32)
            .frame(maxWidth: .infinity)
        }
    }

    private var createGroupPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Start New Group Chat")
                    .font(.system(size: 16, weight: .semibold))
                TextField("Group Name (optional)", text: $newGroupName)
                    .textFieldStyle(.roundedBorder)
                TextField("Member names (comma-separated, 2+)", text: $newGroupMembers)
                    .textFieldStyle(.roundedBorder)
                Button("Create Group") {
                    let members = newGroupMembers
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    guard members.count >= 2 else { return }
                    Task {
                        var args: [String: Any] = ["members": members, "confirm": true]
                        if !newGroupName.isEmpty { args["group_name"] = newGroupName }
                        _ = await client.invoke(tool: "create_group_chat", args: args)
                        newGroupMembers = ""
                        newGroupName = ""
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(WeChatTheme.green)
            }
            .padding(28)
            .frame(maxWidth: 440)
            .background(WeChatTheme.surface)
            .cornerRadius(8)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(WeChatTheme.divider, lineWidth: 1))
            .padding(32)
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Official macOS WeChat 4.x Moments Tab (朋友圈)

struct MomentsTabView: View {
    @ObservedObject var client: WeChatRelayClient
    @State private var showComposerSheet = false
    @State private var postContent = ""
    @State private var uploadedMediaPaths: [String] = []
    @State private var activeCommentMomentId: String? = nil
    @State private var commentDraft = ""

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack {
                Text("Moments")
                    .font(.system(size: 15.5, weight: .medium))
                Spacer()
                Button {
                    Task { await client.loadMoments() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13.5))
                }
                .buttonStyle(.borderless)
                .help("Refresh Moments")

                Button {
                    showComposerSheet = true
                } label: {
                    Image(systemName: "camera")
                        .font(.system(size: 14.5))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.borderless)
                .padding(.leading, 10)
                .help("Post a Moment")
            }
            .padding(.horizontal, 20)
            .frame(height: 52)
            .background(WeChatTheme.headerBackground)

            Rectangle().fill(WeChatTheme.divider).frame(height: 1)

            ScrollView {
                VStack(spacing: 0) {
                    // Official Moments Cover Banner + Overlapping User Avatar
                    ZStack(alignment: .bottomTrailing) {
                        LinearGradient(
                            colors: [
                                Color(red: 0.14, green: 0.22, blue: 0.29),
                                Color(red: 0.08, green: 0.13, blue: 0.18)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .frame(height: 180)

                        HStack(alignment: .center, spacing: 14) {
                            Text(client.hostName.isEmpty ? "WeChat" : client.hostName)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .shadow(radius: 2)
                            WeChatAvatar(name: "Me", size: 62, cornerRadius: 6, customColor: WeChatTheme.green)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(WeChatTheme.surface, lineWidth: 2)
                                )
                        }
                        .padding(.trailing, 24)
                        .offset(y: 22)
                    }
                    .zIndex(1)
                    .padding(.bottom, 34)

                    // Feed Cards
                    if client.moments.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "camera.aperture")
                                .font(.system(size: 36))
                                .foregroundStyle(.secondary.opacity(0.3))
                            Text("No Moments loaded yet")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                            Button("Load Moments") {
                                Task { await client.loadMoments() }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(WeChatTheme.green)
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
                Text("Post to Moments").font(.headline)
                TextEditor(text: $postContent)
                    .font(.system(size: 13.5))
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
                                Task {
                                    if let up = await client.uploadFile(url: url), let p = up.path {
                                        uploadedMediaPaths.append(p)
                                    }
                                }
                            }
                        }
                    } label: {
                        Label("Add Photos (\(uploadedMediaPaths.count))", systemImage: "photo.on.rectangle")
                    }
                    Spacer()
                    Button("Cancel") { showComposerSheet = false }
                    Button("Post") {
                        Task {
                            _ = await client.invoke(tool: "publish_moment", args: [
                                "content": postContent,
                                "media_paths": uploadedMediaPaths,
                                "publish": true
                            ])
                            postContent = ""
                            uploadedMediaPaths = []
                            showComposerSheet = false
                            await client.loadMoments()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(WeChatTheme.green)
                    .disabled(postContent.isEmpty && uploadedMediaPaths.isEmpty)
                }
            }
            .padding(20)
            .frame(width: 440)
        }
    }

    private func momentCard(_ item: MomentItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            WeChatAvatar(name: item.author, size: 40, cornerRadius: 4)

            VStack(alignment: .leading, spacing: 8) {
                Text(item.author)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WeChatTheme.linkBlue)

                Text(item.text)
                    .font(.system(size: 13.5))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)

                if item.media_count > 0 {
                    Label("\(item.media_count) photo\(item.media_count == 1 ? "" : "s") / media", systemImage: "photo.on.rectangle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(WeChatTheme.subtleSurface)
                        .cornerRadius(4)
                }

                HStack {
                    Text(item.time ?? "")
                        .font(.system(size: 11.5))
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
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(WeChatTheme.linkBlue)

                        Button {
                            activeCommentMomentId = (activeCommentMomentId == item.id) ? nil : item.id
                        } label: {
                            Label("Comment", systemImage: "bubble.right")
                                .font(.system(size: 11.5))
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
                            HStack(alignment: .top, spacing: 3) {
                                Text(comment.author)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(WeChatTheme.linkBlue)
                                + (comment.reply_to.map {
                                    Text(" replied ").font(.system(size: 12)).foregroundStyle(.secondary)
                                    + Text($0).font(.system(size: 12, weight: .semibold)).foregroundStyle(WeChatTheme.linkBlue)
                                } ?? Text(""))
                                + Text(": \(comment.text)")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.primary)
                            }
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
                        .tint(WeChatTheme.green)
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

    private let categories = ["All", "Links", "Files", "Images & Videos", "Notes"]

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
            case "Images & Videos": return matchesQuery && (t.contains("image") || t.contains("video"))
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
                    TextField("Search Favorites", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .onSubmit { Task { await client.loadFavorites(query: query) } }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(WeChatTheme.searchFieldBackground)
                .cornerRadius(4)
                .padding(.horizontal, 12)
                .frame(height: 52)
                .background(WeChatTheme.sidebarBackground)

                Rectangle().fill(WeChatTheme.divider).frame(height: 1)

                List(categories, id: \.self, selection: $selectedCategory) { cat in
                    HStack(spacing: 10) {
                        Image(systemName: iconForCategory(cat))
                            .font(.system(size: 13))
                            .foregroundStyle(selectedCategory == cat ? WeChatTheme.green : .secondary)
                            .frame(width: 18)
                        Text(cat)
                            .font(.system(size: 13))
                            .lineLimit(1)
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .background(WeChatTheme.sidebarBackground)
            }
            .frame(minWidth: 160, idealWidth: 220, maxWidth: 300)

            // Right Favorites Cards
            VStack(spacing: 0) {
                HStack {
                    Text(selectedCategory)
                        .font(.system(size: 15.5, weight: .medium))
                    Spacer()
                    Button("Refresh") {
                        Task { await client.loadFavorites(query: query) }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(WeChatTheme.green)
                }
                .padding(.horizontal, 20)
                .frame(height: 52)
                .background(WeChatTheme.headerBackground)

                Rectangle().fill(WeChatTheme.divider).frame(height: 1)

                if filteredFavorites.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "cube.box")
                            .font(.system(size: 38))
                            .foregroundStyle(.secondary.opacity(0.3))
                        Text("No favorites in \(selectedCategory)")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(WeChatTheme.chatCanvas)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(filteredFavorites) { fav in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(fav.title)
                                        .font(.system(size: 13.5))
                                        .foregroundStyle(.primary)
                                        .lineLimit(3)
                                    HStack {
                                        if let src = fav.source {
                                            Text(src).font(.system(size: 11)).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if let t = fav.time {
                                            Text(t).font(.system(size: 11)).foregroundStyle(.secondary)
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
        case "Images & Videos": return "photo"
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
    @State private var searchMode = 0 // 0 = Instant Cache, 1 = Live WeChat

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search all WeChat messages & chats…", text: $query)
                        .textFieldStyle(.plain)
                        .onSubmit { runSearch() }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(minWidth: 180, maxWidth: .infinity)
                .background(WeChatTheme.searchFieldBackground)
                .cornerRadius(5)

                Picker("Search Mode", selection: $searchMode) {
                    Text("Instant Cache").tag(0)
                    Text("Live WeChat").tag(1)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 220)
                .layoutPriority(1)

                Button("Search") { runSearch() }
                    .buttonStyle(.borderedProminent)
                    .tint(WeChatTheme.green)
                    .fixedSize()
            }
            .padding(.horizontal, 20)
            .frame(height: 52)
            .background(WeChatTheme.headerBackground)

            Rectangle().fill(WeChatTheme.divider).frame(height: 1)

            if client.searchHits.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 38))
                        .foregroundStyle(.secondary.opacity(0.25))
                    Text("Instant Cache searches your local SQLite message archive; Live WeChat queries the running Mac WeChat window.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(WeChatTheme.chatCanvas)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(client.searchHits) { hit in
                            HStack(spacing: 12) {
                                WeChatAvatar(name: hit.chat_name, size: 38, cornerRadius: 4)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(hit.chat_name)
                                            .font(.system(size: 13.5, weight: .semibold))
                                        Spacer()
                                        if let t = hit.time {
                                            Text(t).font(.system(size: 11)).foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(hit.text)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                            .onTapGesture {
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
    }

    private func runSearch() {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Task {
            if searchMode == 0 {
                await client.searchCache(query: query)
            } else {
                await client.globalSearch(query: query)
            }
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
            .frame(height: 52)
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
                        .accessibilityLabel("Text Size Scale")
                        .accessibilityValue(displaySettings.percentageLabel)

                        HStack(spacing: 8) {
                            Text("Shortcuts: ⌘+ Zoom In · ⌘- Zoom Out · ⌘0 Actual Size")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Spacer()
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

                Section("WeChat Relay Connection (LAN · Tailscale · Cloudflare Tunnel)") {
                    TextField("Relay Server URL", text: $client.relayURL, prompt: Text("https://127.0.0.1:8765 or https://wechat.example.com"))
                    SecureField("Bearer Token (recommended for LAN/Tunnel)", text: $client.token)
                    TextField("Pinned TLS SHA-256 Fingerprint (optional, for self-signed https://)", text: $client.tlsPinnedFingerprint, prompt: Text("AA:BB:CC:... (leave empty for standard CA / Cloudflare)"))
                    HStack {
                        Circle()
                            .fill(client.isConnected ? WeChatTheme.green : WeChatTheme.badgeRed)
                            .frame(width: 9, height: 9)
                        Text(client.statusMessage)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer()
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
                            .tint(WeChatTheme.green)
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
                    Toggle("Require Touch ID / Password on Launch", isOn: $lockManager.requireLockOnLaunch)
                        .font(.system(size: 13))
                    Text("Locks WeChat Relay behind Touch ID or your macOS login password when the app opens.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if lockManager.requireLockOnLaunch {
                        Button("Lock Now") {
                            lockManager.isLocked = true
                            lockManager.authenticate()
                        }
                        .controlSize(.small)
                    }
                }

                Section("Discovered LAN Relays (Bonjour)") {
                    HStack {
                        Text(bonjour.isScanning ? "Scanning _wechat-relay._tcp on local network…" : "Local network relay discovery")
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
                                .tint(WeChatTheme.green)
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Section("Saved Relay Profiles (Home · Office · Remote Tunnel)") {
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
                                }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                            }
                        }
                    }
                    HStack {
                        TextField("Profile name (e.g. Home Mac, Office Tunnel)", text: $newProfileName)
                        Button("Save Current") {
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
                        Button("Refresh Instances") {
                            Task { await client.refreshInstances() }
                        }
                        Button("Remote Login QR") {
                            showQRSheet = true
                            Task { await client.fetchLoginQR() }
                        }
                    }
                }

                Section("Local SQLite Message Cache") {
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
                    Text("Remote WeChat Login QR")
                        .font(.headline)
                    Spacer()
                    if let state = client.loginState {
                        Text(state)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let img = client.loginQRImage {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 320, maxHeight: 360)
                        .cornerRadius(8)
                } else {
                    ProgressView("Capturing WeChat window from host...")
                        .frame(width: 280, height: 220)
                }
                HStack {
                    Button("Refresh QR") {
                        Task { await client.fetchLoginQR() }
                    }
                    Spacer()
                    Button("Close") { showQRSheet = false }
                        .buttonStyle(.borderedProminent)
                        .tint(WeChatTheme.green)
                }
            }
            .padding(20)
            .frame(minWidth: 360)
        }
    }
}
