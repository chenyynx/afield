import Foundation

/// One destination of the bottom tab bar.
///
/// A plain `String`-backed enum so the persisted shell state stays readable
/// and an unknown future tab decodes as a failure (the store then falls back
/// to the default model) instead of silently selecting the wrong pane.
///
/// The old `.devices` tab is gone: the Chat tab owns the device list at its
/// root now (2026-11-28). Snapshots that still say `.devices` are migrated by
/// `V2RestorationStore`.
nonisolated enum ShellTab: String, Codable, Equatable, CaseIterable, Sendable {
    case chat
    case wiki
    case files
    case artifacts
}

/// The conversation at the bottom of the Chat tab's stack.
nonisolated enum ChatTabRoot: Codable, Equatable, Sendable {
    case session(V2SessionID)
    case newSession(workspace: String?)
}

/// The Chat tab's two peer modes. `查看全部` switches to the list mode; it
/// does not push the list over the conversation (that stacked the drawer
/// close and a NavigationStack push into two visible motions).
nonisolated enum ChatTabMode: Codable, Equatable, Sendable {
    case conversation(ChatTabRoot)
    case list
}

/// One page pushed above the list inside the list mode. Every row in the
/// list pushes; the system back button returns to the list.
nonisolated enum ChatTabRoute: Codable, Equatable, Hashable, Sendable {
    case session(V2SessionID)
    case newSession(workspace: String?)
}

/// Which page the Chat tab opens on at launch. Stored outside the pane
/// snapshot: it is a user preference, not navigation state.
nonisolated enum ShellStartPage: String, Codable, CaseIterable, Sendable {
    case auto
    case chat
    case list

    static let storageKey = "afield.shell.startPage"

    static func current(_ defaults: UserDefaults = .standard) -> ShellStartPage {
        ShellStartPage(rawValue: defaults.string(forKey: storageKey) ?? "") ?? .auto
    }

    var title: String {
        switch self {
        case .auto: return String(localized: "自动")
        case .chat: return String(localized: "会话")
        case .list: return String(localized: "列表")
        }
    }
}

/// Pure navigation state for the tab shell: which tab is selected, which of
/// the Chat tab's two modes is visible, and the pages pushed above the list.
///
/// The two modes are peers: `查看全部` switches to the list in place (no
/// NavigationStack push), so only the drawer's close animates. Every row in
/// the list pushes a session/compose page above the list.
nonisolated struct ShellPanesModel: Codable, Equatable, Sendable {
    var selectedTab: ShellTab = .chat
    var chatMode: ChatTabMode = .conversation(.newSession(workspace: nil))
    /// Pushes above the list while `chatMode == .list`; empty is the list root.
    var listPath: [ChatTabRoute] = []
    /// The device whose page the list shows. Nil means "pick the first online
    /// connector".
    var chatDevice: V2ConnectorID?
    /// The last conversation opened. The `chat` start page reopens it.
    var lastSessionID: V2SessionID?
    /// Bumped by every navigation intent that lands on the Chat tab.
    ///
    /// The bar's own taps no longer write `selectedTab` here: writing this
    /// struct re-runs `ChatShellView.body`, which re-pushed the pages'
    /// hosting root three times per switch (b1887: shellBody=3, hostSet=3).
    /// The live tab is `ShellTabSelection`; this counter is how an intent
    /// ("open this session", "show the list") tells it to move to Chat even
    /// when the stored `selectedTab` already reads `.chat`. Not persisted.
    var chatRequest = 0

    private enum CodingKeys: String, CodingKey {
        case selectedTab, chatMode, listPath, chatDevice, lastSessionID
    }

    mutating func requestChat() {
        selectedTab = .chat
        chatRequest &+= 1
    }

    /// The session whose timeline is actually on screen.
    ///
    /// The list root names no session; a session pushed above the list and a
    /// conversation root do.
    func visibleSessionId(obscured: Bool) -> V2SessionID? {
        guard !obscured, selectedTab == .chat else { return nil }
        switch chatMode {
        case .list:
            guard case let .session(id)? = listPath.last else { return nil }
            return id
        case let .conversation(root):
            guard case let .session(id) = root else { return nil }
            return id
        }
    }

    var isListMode: Bool {
        if case .list = chatMode { return true }
        return false
    }

    /// Sidebar session rows replace the conversation and clear the list
    /// stack, so the reader lands on the conversation (no push).
    mutating func openChatSession(_ id: V2SessionID) {
        requestChat()
        chatMode = .conversation(.session(id))
        listPath = []
        lastSessionID = id
    }

    /// A notification tap outranks the restored pane snapshot: a session tap
    /// lands on the Chat tab's conversation in place, dropping the restored
    /// list stack; an encrypted/device-only tap lands on that device's page.
    /// Nil (no tap was waiting for the shell) leaves the restored panes
    /// untouched. `ChatShellView.loadPanes` applies this after the start-page
    /// preference, so a tap also beats the launch page.
    mutating func applyNotificationTarget(_ target: NotificationLaunchTarget?) {
        guard let target else { return }
        switch target {
        case let .session(id):
            openChatSession(id)
        case let .device(id):
            openDevice(id)
        }
    }

    /// Sidebar/global compose replaces the conversation.
    mutating func startNewChat(workspace: String? = nil) {
        requestChat()
        chatMode = .conversation(.newSession(workspace: workspace))
        listPath = []
    }

    /// "查看全部": switch to the list mode. The list root appears in place;
    /// only the drawer's close animates.
    mutating func showList(device: V2ConnectorID? = nil) {
        requestChat()
        if let device { chatDevice = device }
        chatMode = .list
        listPath = []
    }

    mutating func openDevice(_ id: V2ConnectorID) {
        requestChat()
        chatDevice = id
        chatMode = .list
        listPath = []
    }

    /// A list row's session: always a push above the list.
    mutating func pushChatSession(_ id: V2SessionID) {
        requestChat()
        if case .list = chatMode {
            listPath.append(.session(id))
        } else {
            chatMode = .conversation(.session(id))
            listPath = []
        }
        lastSessionID = id
    }

    /// A list row's compose page: always a push above the list.
    mutating func pushNewChat(workspace: String? = nil) {
        requestChat()
        if case .list = chatMode {
            listPath.append(.newSession(workspace: workspace))
        } else {
            chatMode = .conversation(.newSession(workspace: workspace))
            listPath = []
        }
    }

    /// A send staged a session from the compose page it was composed on. The
    /// compose page turns into that session's page in place: in list mode the
    /// list (and its system back button) stays beneath it, and in the
    /// conversation mode the root simply becomes the session. This is not a
    /// navigation intent, so it must never rebuild the tree.
    ///
    /// `staged` names the `local:` id the page already shows once the send
    /// was staged; the server bind then only renames that page. Without it
    /// (the creation was staged and bound before the shell rendered either
    /// step) a compose page still turns into the session in place.
    mutating func stageNewChat(_ id: V2SessionID, staged: V2SessionID? = nil) {
        switch chatMode {
        case .list:
            if case .newSession? = listPath.last {
                listPath.removeLast()
                listPath.append(.session(id))
            } else if let staged, case let .session(top)? = listPath.last, top == staged {
                listPath.removeLast()
                listPath.append(.session(id))
            } else if case let .session(top)? = listPath.last, top == id {
                // Already on the created session's page.
            } else {
                openChatSession(id)
                return
            }
        case let .conversation(root):
            if case .newSession = root {
                chatMode = .conversation(.session(id))
            } else if let staged, case let .session(rootID) = root, rootID == staged {
                chatMode = .conversation(.session(id))
            } else if case let .session(rootID) = root, rootID == id {
                // Already the conversation root.
            } else {
                openChatSession(id)
                return
            }
        }
        requestChat()
        lastSessionID = id
    }

    /// The created session replaces the compose page it was pushed from; the
    /// back button then returns to the list. `staged` is the `local:` id the
    /// compose page already became when the send was staged — the creation
    /// then finishes on the page it is already showing instead of rebuilding
    /// the stack.
    mutating func finishNewChat(_ id: V2SessionID, staged: V2SessionID? = nil) {
        stageNewChat(id, staged: staged)
    }

    /// Snapshots may name a page that no longer exists: a `local:` id lives
    /// only as long as the launch that staged it (after a relaunch its
    /// creation either bound to a server id or was dropped). Restoring such a
    /// route would open a dead page, so those pages are dropped and the
    /// conversation root falls back to the compose page.
    func restoredAtLaunch() -> ShellPanesModel {
        var copy = self
        copy.listPath.removeAll { route in
            if case let .session(id) = route { return id.hasPrefix("local:") }
            return false
        }
        if case let .conversation(root) = copy.chatMode,
           case let .session(id) = root, id.hasPrefix("local:") {
            copy.chatMode = .conversation(.newSession(workspace: nil))
        }
        if copy.lastSessionID?.hasPrefix("local:") == true { copy.lastSessionID = nil }
        return copy
    }

    /// Applies the user's launch preference. `auto` keeps the restored state.
    mutating func applyStartPage(_ page: ShellStartPage) {
        requestChat()
        switch page {
        case .auto:
            return
        case .list:
            chatMode = .list
            listPath = []
        case .chat:
            if let id = lastSessionID {
                chatMode = .conversation(.session(id))
            } else {
                chatMode = .conversation(.newSession(workspace: nil))
            }
            listPath = []
        }
    }
}
