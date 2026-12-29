import AppKit
import SwiftUI
import XCTest
@testable import WeChatDesktop

final class ChatLayoutTests: XCTestCase {
    func testSplitKeepsBothPanesUsableAcrossZoomAndResize() {
        for window in stride(from: 640, through: 2560, by: 16) {
            for zoom in [0.8, 1.0, 1.5, 2.0] {
                let layout = ChatLayout(width: CGFloat(window - 60), scale: zoom)
                for preferred in [0.0, 100, 350, 624, 2000] {
                    let sidebar = layout.sidebarWidth(preferred: preferred)
                    XCTAssertGreaterThanOrEqual(sidebar, 210)
                    XCTAssertGreaterThanOrEqual(layout.width - sidebar - 1, 360)
                }
            }
        }
    }

    func testWideSplitCanBeRestoredAfterShrinking() {
        let wide = ChatLayout(width: 1415, scale: 1)
        let narrow = ChatLayout(width: 580, scale: 1)
        XCTAssertEqual(wide.sidebarWidth(preferred: 624), 624)
        XCTAssertLessThan(narrow.sidebarWidth(preferred: 624), 220)
        XCTAssertGreaterThan(ChatLayout(width: 1415, scale: 2).sidebarWidth(preferred: 0),
                             wide.sidebarWidth(preferred: 0))
    }

    func testComposerFitsShortAndTallWindows() {
        let short = ChatLayout.editorHeight(available: 390, scale: 2)
        XCTAssertGreaterThanOrEqual(short, 80)
        XCTAssertLessThanOrEqual(short, 100)
        XCTAssertLessThanOrEqual(ChatLayout.editorHeight(available: 2000, scale: 1), 156)
    }

    @MainActor
    func testTextContrastInBothAppearances() throws {
        func luminance(_ color: Color) throws -> CGFloat {
            let rgb = try XCTUnwrap(NSColor(color).usingColorSpace(.sRGB))
            func linear(_ v: CGFloat) -> CGFloat {
                v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        for name in [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                for (foreground, background) in [
                    (Color.white, WeChatTheme.chatSelection), (.white, WeChatTheme.badgeRed),
                    (.black, WeChatTheme.selfBubble), (WeChatTheme.linkBlue, WeChatTheme.chatCanvas),
                    (WeChatTheme.metadata, WeChatTheme.sidebarBackground),
                    (WeChatTheme.metadata, WeChatTheme.pinnedRow),
                    (WeChatTheme.actionText, WeChatTheme.sidebarBackground),
                    (WeChatTheme.actionText, WeChatTheme.chatCanvas)
                ] + WeChatTheme.avatarColors.map({ (Color.white, $0) }) {
                    do {
                        let a = try luminance(foreground)
                        let b = try luminance(background)
                        XCTAssertGreaterThanOrEqual((max(a, b) + 0.05) / (min(a, b) + 0.05), 4.5, "\(name) \(foreground)")
                    } catch { XCTFail("\(error)") }
                }
            }
        }
    }
}
