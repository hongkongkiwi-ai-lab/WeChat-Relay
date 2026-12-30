import SwiftUI

// MARK: - Group & Chat Info / Management Sheet

public struct MobileChatInfoSheet: View {
    @ObservedObject public var client: MobileRelayClient
    public let chatName: String
    @Environment(\.dismiss) private var dismiss

    @State private var newGroupName: String = ""
    @State private var newNotice: String = ""
    @State private var inviteInput: String = ""
    @State private var groupRemark: String = ""
    @State private var myAlias: String = ""
    @State private var showRenameAlert = false
    @State private var showNoticeSheet = false
    @State private var showInviteSheet = false
    @State private var showLeaveConfirm = false
    @State private var statusFeedback: String? = nil

    public init(client: MobileRelayClient, chatName: String) {
        self.client = client
        self.chatName = chatName
    }

    private var isGroup: Bool {
        if let info = client.chatInfo { return info.is_group }
        return chatName.contains("群") || chatName.contains("Group") || (client.chatInfo?.members.count ?? 0) > 1
    }

    public var body: some View {
        NavigationStack {
            List {
                Section("Summary") {
                    LabeledContent("Chat", value: client.chatInfo?.chat_name ?? chatName)
                    LabeledContent("Type", value: isGroup ? "Group Chat" : "Direct Chat")
                    if let count = client.chatInfo?.member_count {
                        LabeledContent("Members", value: "\(count)")
                    }
                    if let wid = client.chatInfo?.wechat_id, !wid.isEmpty {
                        LabeledContent("WeChat ID", value: wid)
                    }
                    if let region = client.chatInfo?.region, !region.isEmpty {
                        LabeledContent("Region", value: region)
                    }
                    if let notice = client.chatInfo?.group_notice, !notice.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Group Notice").font(.caption).foregroundStyle(.secondary)
                            Text(notice).font(.subheadline)
                        }
                    }
                }

                if let members = client.chatInfo?.members, !members.isEmpty {
                    Section("Members (\(members.count))") {
                        ForEach(members, id: \.self) { member in
                            HStack {
                                MobileAvatarView(client: client, name: member, size: 32)
                                Text(member).font(.subheadline)
                                Spacer()
                            }
                            .swipeActions(edge: .trailing) {
                                if isGroup {
                                    Button("Remove", role: .destructive) {
                                        Task {
                                            let ok = await client.manageGroupChat(
                                                chatName: chatName,
                                                action: "remove_members",
                                                members: [member]
                                            )
                                            statusFeedback = ok ? "Removed \(member)" : client.lastError
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                if isGroup {
                    Section("Group Management") {
                        Button {
                            newGroupName = client.chatInfo?.chat_name ?? chatName
                            showRenameAlert = true
                        } label: {
                            Label("Rename Group", systemImage: "pencil")
                        }

                        Button {
                            newNotice = client.chatInfo?.group_notice ?? ""
                            showNoticeSheet = true
                        } label: {
                            Label("Edit Group Notice", systemImage: "megaphone")
                        }

                        Button {
                            inviteInput = ""
                            showInviteSheet = true
                        } label: {
                            Label("Invite Members", systemImage: "person.badge.plus")
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            TextField("Group Remark", text: $groupRemark)
                            TextField("My Alias in Group", text: $myAlias)
                            Button("Save Remark / Alias") {
                                Task {
                                    let ok = await client.editGroupChatInfo(
                                        chatName: chatName,
                                        groupRemark: groupRemark.trimmingCharacters(in: .whitespacesAndNewlines),
                                        myAliasInGroup: myAlias.trimmingCharacters(in: .whitespacesAndNewlines)
                                    )
                                    statusFeedback = ok ? "Updated group settings" : client.lastError
                                }
                            }
                            .disabled(
                                groupRemark.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                && myAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            )
                        }

                        Button(role: .destructive) {
                            showLeaveConfirm = true
                        } label: {
                            Label("Leave Group", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                }

                if !client.chatInfoLines.isEmpty {
                    Section("Details") {
                        ForEach(client.chatInfoLines, id: \.self) { line in
                            Text(line).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                if let feedback = statusFeedback {
                    Section {
                        Text(feedback).font(.caption).foregroundStyle(MobileTheme.green)
                    }
                }
            }
            .navigationTitle("Chat Info")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await client.loadChatInfo(chatName: chatName) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .task {
                await client.loadChatInfo(chatName: chatName)
                groupRemark = client.chatInfo?.group_remark ?? ""
                myAlias = client.chatInfo?.my_alias ?? ""
            }
            .alert("Rename Group", isPresented: $showRenameAlert) {
                TextField("New group name", text: $newGroupName)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    let target = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !target.isEmpty else { return }
                    Task {
                        let ok = await client.manageGroupChat(chatName: chatName, action: "rename_group", newName: target)
                        statusFeedback = ok ? "Group renamed to \(target)" : client.lastError
                    }
                }
            }
            .sheet(isPresented: $showNoticeSheet) {
                NavigationStack {
                    Form {
                        Section("Group Notice") {
                            TextEditor(text: $newNotice).frame(minHeight: 120)
                        }
                    }
                    .navigationTitle("Edit Notice")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showNoticeSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Publish") {
                                let text = newNotice.trimmingCharacters(in: .whitespacesAndNewlines)
                                showNoticeSheet = false
                                Task {
                                    let ok = await client.manageGroupChat(chatName: chatName, action: "edit_notice", notice: text)
                                    statusFeedback = ok ? "Notice updated" : client.lastError
                                }
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: $showInviteSheet) {
                NavigationStack {
                    Form {
                        Section("Invite Members") {
                            TextField("Names (comma-separated)", text: $inviteInput)
                        }
                    }
                    .navigationTitle("Invite to Group")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showInviteSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Invite") {
                                let members = inviteInput
                                    .split(separator: ",")
                                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                    .filter { !$0.isEmpty }
                                showInviteSheet = false
                                guard !members.isEmpty else { return }
                                Task {
                                    let ok = await client.manageGroupChat(
                                        chatName: chatName,
                                        action: "invite_members",
                                        members: members
                                    )
                                    statusFeedback = ok ? "Invited \(members.count) member(s)" : client.lastError
                                }
                            }
                        }
                    }
                }
            }
            .confirmationDialog("Leave Group?", isPresented: $showLeaveConfirm, titleVisibility: .visible) {
                Button("Leave Group", role: .destructive) {
                    Task {
                        let ok = await client.manageGroupChat(chatName: chatName, action: "leave_group")
                        if ok { dismiss() }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You will leave \(chatName) on the connected WeChat desktop host.")
            }
        }
    }
}

// MARK: - Favorites View

public struct MobileFavoritesView: View {
    @ObservedObject public var client: MobileRelayClient
    @State private var query: String = ""

    public init(client: MobileRelayClient) {
        self.client = client
    }

    public var body: some View {
        List {
            if client.favorites.isEmpty {
                ContentUnavailableView(
                    "No Favorites",
                    systemImage: "star.square.on.square",
                    description: Text("Starred messages and saved items from WeChat appear here.")
                )
            } else {
                ForEach(client.favorites) { fav in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(fav.title)
                                .font(.headline)
                                .lineLimit(2)
                            Spacer()
                            if let t = fav.time {
                                Text(t).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        HStack(spacing: 8) {
                            if let src = fav.source, !src.isEmpty {
                                Text(src).font(.caption).foregroundStyle(.secondary)
                            }
                            if let kind = fav.item_type, !kind.isEmpty {
                                Text(kind)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(MobileTheme.green.opacity(0.14))
                                    .foregroundStyle(MobileTheme.green)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .listStyle(.plain)
        .searchable(text: $query, prompt: "Filter favorites...")
        .onSubmit(of: .search) {
            Task { await client.loadFavorites(query: query) }
        }
        .refreshable {
            await client.loadFavorites(query: query)
        }
        .task {
            await client.loadFavorites(query: query)
        }
        .navigationTitle("Favorites")
    }
}
