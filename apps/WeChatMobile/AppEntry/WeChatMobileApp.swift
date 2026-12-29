import SwiftUI
import WeChatMobileKit

@main
struct WeChatMobileApp: App {
    @StateObject private var manager = RelayAccountManager()

    var body: some Scene {
        WindowGroup {
            MobileRootView(manager: manager)
        }
    }
}
