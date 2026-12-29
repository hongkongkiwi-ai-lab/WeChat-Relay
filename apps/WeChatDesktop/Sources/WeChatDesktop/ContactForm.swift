import SwiftUI

enum ContactAction {
    case add, group

    var title: String { self == .group ? "Start Group Chat" : "Add Contact" }
    var submitTitle: String { self == .group ? "Create Group" : "Send Request" }

    static func members(_ input: String) -> [String] {
        var seen = Set<String>()
        return input.split(whereSeparator: { ",，\n".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    func arguments(target: String, detail: String) -> [String: Any]? {
        let value = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let extra = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case .add:
            guard !value.isEmpty else { return nil }
            return ["wechat_id": value, "greeting": extra, "confirm": true]
        case .group:
            let members = Self.members(value)
            guard members.count >= 2 else { return nil }
            var args: [String: Any] = ["members": members, "confirm": true]
            if !extra.isEmpty { args["group_name"] = extra }
            return args
        }
    }
}

/// Both entry points share the same validation, labels and submission behavior.
struct ContactForm: View {
    @ObservedObject var client: WeChatRelayClient
    let action: ContactAction
    @Binding var target: String
    @Binding var detail: String
    var close: (() -> Void)?
    @State private var sending = false
    @State private var error: String?
    @State private var completed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(action.title)
                .wechatFont(17, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 6) {
                field(action == .group ? "Members" : "WeChat ID or phone", text: $target)
                if action == .group {
                    Text("Enter at least two names, separated by commas.")
                        .wechatFont(12)
                        .foregroundStyle(WeChatTheme.metadata)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            field(action == .group ? "Group name (optional)" : "Greeting (optional)", text: $detail)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            } else if completed {
                Label(action == .group ? "Group created" : "Request sent", systemImage: "checkmark.circle")
                    .foregroundStyle(WeChatTheme.actionText)
            }
            HStack {
                if let close {
                    Button("Cancel", action: close)
                        .keyboardShortcut(.cancelAction)
                }
                Spacer()
                if sending { ProgressView().controlSize(.small) }
                Button(action.submitTitle, action: submit)
                    .buttonStyle(.borderedProminent)
                    .tint(WeChatTheme.chatSelection)
                    .disabled(action.arguments(target: target, detail: detail) == nil)
            }
        }
        .disabled(sending)
        .interactiveDismissDisabled(sending)
        .onChange(of: target) { _, value in
            if !value.isEmpty { completed = false }
            error = nil
        }
        .padding(20)
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).wechatFont(13, weight: .medium).accessibilityHidden(true)
            TextField(title, text: text, prompt: Text(""), axis: .vertical)
                .lineLimit(1...3)
                .textFieldStyle(.roundedBorder)
                .wechatFont(14)
        }
    }

    private func submit() {
        guard !sending, let args = action.arguments(target: target, detail: detail) else { return }
        sending = true
        error = nil
        Task {
            defer { sending = false }
            let tool = action == .group ? "create_group_chat" : "add_contact_by_wechat_id"
            let response = await client.invoke(tool: tool, args: args)
            guard response["ok"] as? Bool == true else {
                error = response["error"] as? String ?? "Couldn’t confirm this action. Check WeChat before trying again."
                return
            }
            target = ""
            detail = ""
            completed = true
            close?()
        }
    }
}

struct QuickContactSheet: View {
    @ObservedObject var client: WeChatRelayClient
    let action: ContactAction
    @Environment(\.wechatFontScale) private var scale
    @Environment(\.dismiss) private var dismiss
    @State private var target = ""
    @State private var detail = ""

    var body: some View {
        ScrollView {
            ContactForm(client: client, action: action, target: $target, detail: $detail) { dismiss() }
        }
        .frame(width: 420, height: (action == .group ? 260 : 228) + max(0, scale - 1) * 120)
    }
}
