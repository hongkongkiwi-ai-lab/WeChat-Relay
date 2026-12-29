import SwiftUI

struct ChatLayout {
    let width: CGFloat
    let scale: CGFloat

    // Reserve a usable editor even when restoring a wide split on a smaller display.
    var sidebarRange: ClosedRange<CGFloat> {
        let upper = max(0, min(width * 0.6, width - 361))
        return min(210, upper)...upper
    }

    func sidebarWidth(preferred: CGFloat) -> CGFloat {
        let automatic = max(300, width * min(0.46, 0.32 + 0.2 * (scale - 1)), 260 * scale)
        return min(sidebarRange.upperBound, max(sidebarRange.lowerBound, preferred > 0 ? preferred : automatic))
    }

    static func editorHeight(available: CGFloat, scale: CGFloat) -> CGFloat {
        min(156, max(42 * scale, available * 0.13))
    }
}

struct ChatWorkspace: View {
    @ObservedObject var client: WeChatRelayClient
    @Binding var searchText: String
    @Environment(\.wechatFontScale) private var scale
    @AppStorage("chatSidebarWidth") private var preferredWidth = 0.0
    @State private var dragOrigin: CGFloat?
    @State private var hovering = false
    @FocusState private var resizing: Bool

    var body: some View {
        GeometryReader { proxy in
            let layout = ChatLayout(width: proxy.size.width, scale: scale)
            let width = layout.sidebarWidth(preferred: preferredWidth)
            HStack(spacing: 0) {
                ChatListSidebar(client: client, searchText: $searchText, compactRows: width < 210 * scale)
                    .frame(width: width)
                WeChatTheme.sidebarBackground.frame(width: 1)
                ChatDetailView(client: client)
                    .frame(maxWidth: .infinity)
            }
            .overlay(alignment: .leading) {
                splitter(layout, width: width).offset(x: width - 5)
            }
        }
    }

    private func splitter(_ layout: ChatLayout, width: CGFloat) -> some View {
        func adjust(_ value: CGFloat) {
            preferredWidth = min(layout.sidebarRange.upperBound, max(layout.sidebarRange.lowerBound, value))
        }
        return Rectangle()
            .fill(resizing || hovering ? Color.accentColor : .clear)
            .frame(width: 3)
            .frame(width: 11)
            .contentShape(Rectangle())
            .onHover { inside in
                hovering = inside
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .onDisappear {
                if hovering {
                    hovering = false
                    NSCursor.pop()
                }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    if dragOrigin == nil { dragOrigin = width }
                    adjust((dragOrigin ?? width) + drag.translation.width)
                }
                .onEnded { _ in dragOrigin = nil })
            .onTapGesture(count: 2) { preferredWidth = 0 }
            .focusable()
            .focused($resizing)
            .onKeyPress(.leftArrow) { adjust(width - 16); return .handled }
            .onKeyPress(.rightArrow) { adjust(width + 16); return .handled }
            .onKeyPress(.return) { preferredWidth = 0; return .handled }
            .accessibilityElement()
            .accessibilityLabel("Chat list width")
            .accessibilityValue("\(Int(width)) points")
            .accessibilityHint("Use Left or Right Arrow to resize. Return restores automatic sizing.")
            .accessibilityAdjustableAction { direction in
                adjust(width + (direction == .increment ? 16 : -16))
            }
            .accessibilityAction(named: "Reset width") { preferredWidth = 0 }
    }
}
