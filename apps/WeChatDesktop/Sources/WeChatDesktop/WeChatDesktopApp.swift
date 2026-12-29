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

    var body: some Scene {
        WindowGroup("WeChat") {
            RootWorkspaceView(client: client)
                .frame(minWidth: 960, minHeight: 640)
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                    client.connect()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 740)
    }
}

struct RootWorkspaceView: View {
    @ObservedObject var client: WeChatRelayClient
    @State private var selectedTab: AppTab = .chats
    @State private var chatSearch = ""

    var body: some View {
        HStack(spacing: 0) {
            // Official macOS WeChat 4.x Dark Icon Rail (60pt wide, #2E2E2E)
            VStack(spacing: 16) {
                // User Avatar + Connection Status Dot
                ZStack(alignment: .bottomTrailing) {
                    WeChatAvatar(name: "Me", size: 36, cornerRadius: 4, customColor: WeChatTheme.green)
                    Circle()
                        .fill(client.isConnected ? WeChatTheme.green : WeChatTheme.badgeRed)
                        .frame(width: 10, height: 10)
                        .overlay(Circle().stroke(WeChatTheme.railBackground, lineWidth: 1.5))
                        .offset(x: 2, y: 2)
                }
                .padding(.top, 34) // Clears macOS traffic-light window controls
                .help(client.statusMessage)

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
                                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Color.white.opacity(0.65))
                                    .lineLimit(1)
                            }
                        }
                        .frame(width: 46, height: 36)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .frame(width: 46)
                    .help("Switch WeChat Instance (\(client.instances.count) running)")
                }

                RailButton(
                    icon: "line.3.horizontal",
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
            Group {
                switch selectedTab {
                case .chats:
                    HSplitView {
                        ChatListSidebar(
                            client: client,
                            searchText: $chatSearch,
                            selectedTab: $selectedTab
                        )
                        .frame(minWidth: 240, idealWidth: 268, maxWidth: 330)

                        ChatDetailView(client: client)
                            .frame(minWidth: 500)
                    }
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
        .alert("WeChat Relay Notice", isPresented: Binding(
            get: { client.lastError != nil },
            set: { if !$0 { client.lastError = nil } }
        )) {
            Button("OK") { client.lastError = nil }
        } message: {
            Text(client.lastError ?? "")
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
                    .foregroundStyle(active ? WeChatTheme.green : Color.white.opacity(0.68))
                    .frame(width: 38, height: 38)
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
    }
}
