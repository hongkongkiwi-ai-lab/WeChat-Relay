import SwiftUI
import XCTest
@testable import WeChatDesktop

final class DesktopReviewTests: XCTestCase {
    @MainActor
    func testZoomBoundsAndShortcutSteps() {
        XCTAssertEqual(WeChatDisplaySettings.clamp(0.5), 0.8)
        XCTAssertEqual(WeChatDisplaySettings.clamp(3), 2)
        var scale: CGFloat = 1
        for _ in 0..<10 { scale = WeChatDisplaySettings.clamp(scale + WeChatDisplaySettings.step) }
        XCTAssertEqual(scale, 2)
        for _ in 0..<10 { scale = WeChatDisplaySettings.clamp(scale - WeChatDisplaySettings.step) }
        XCTAssertEqual(scale, 1)
    }

    func testGroupRequiresTwoDistinctMembers() {
        XCTAssertNil(ContactAction.group.arguments(target: "   , ,", detail: "Project"))
        XCTAssertNil(ContactAction.group.arguments(target: "Alex, Alex", detail: ""))
        let args = ContactAction.group.arguments(target: "Alex， 林\nMina,Alex,", detail: " Project ")
        XCTAssertEqual(args?["members"] as? [String], ["Alex", "林", "Mina"])
        XCTAssertEqual(args?["group_name"] as? String, "Project")
        XCTAssertNil(ContactAction.group.arguments(target: "Alex,林", detail: " ")?["group_name"])
    }

    func testContactRequestTrimsInputAndRejectsBlankIDs() {
        XCTAssertNil(ContactAction.add.arguments(target: " \n ", detail: "Hello"))
        let args = ContactAction.add.arguments(target: " example_id ", detail: " Hi ")
        XCTAssertEqual(args?["wechat_id"] as? String, "example_id")
        XCTAssertEqual(args?["greeting"] as? String, "Hi")
    }

    @MainActor
    func testCompactRowFitsSmallestSplitAtEveryTextSize() {
        let chat = ChatSession(name: "Studio • Planning 设计小组", unread: true, unread_count: 112,
                               muted: false, pinned: true, mentioned_me: true, has_draft: true,
                               time: "Yesterday", preview: "A long message preview for the team", is_active: true)
        for step in 8...20 {
            let scale = CGFloat(step) / 10
            let row = ChatRowView(chat: chat, isSelected: true, compact: true)
                .environment(\.wechatFontScale, scale)
            let host = NSHostingController(rootView: row)
            let size = host.sizeThatFits(in: CGSize(width: 210, height: 1000))
            XCTAssertLessThanOrEqual(size.width, 210)
            XCTAssertLessThan(size.height, 200)
        }
    }
}
