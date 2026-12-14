import Foundation
import Observation

@MainActor @Observable final class ProjectSidebarPreferences {
    static let sessionListKey = "afield.native.sidebar.session-list"
    static let compactSessionListKey = "afield.native.sidebar.session-list.compact"
    /// Defaults for the two keys above, read by every `@AppStorage` that
    /// declares them so no view can disagree on a fresh install. Session-list
    /// mode (project mode off) with single-line rows is the default
    /// (2026-12-03); a value the user already toggled is stored and wins.
    static let sessionListDefault = true
    static let compactSessionListDefault = true
    /// 「显示Runtime角标」. Stays unset (nil) until the user flips it; until
    /// then the badge follows `runtimeBadgeAutoDefault`.
    static let runtimeBadgeKey = "afield.native.sidebar.session-list.runtime-badge"
    /// JSON `[deviceID: [runtimeType]]` of configured runtimes, written each
    /// time the new-session page loads a device's inventory, so the sidebar
    /// can count them without fetching anything itself.
    static let configuredRuntimeTypesKey = "afield.native.sidebar.configured-runtime-types"

    static func recordConfiguredRuntimeTypes(_ types: [String], device: String,
                                             defaults: UserDefaults = .standard) {
        let stored = defaults.data(forKey: configuredRuntimeTypesKey) ?? Data()
        var configured = (try? JSONDecoder().decode([String: [String]].self, from: stored)) ?? [:]
        let sorted = Array(Set(types)).sorted()
        guard configured[device] != sorted else { return }
        configured[device] = sorted
        if let data = try? JSONEncoder().encode(configured) {
            defaults.set(data, forKey: configuredRuntimeTypesKey)
        }
    }
    var expandedProjects: Set<String> { didSet { persist() } }
    var projectsExpanded: Bool { didSet { persist() } }
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String?

    private struct Saved: Codable {
        var expandedProjects: Set<String> = []
        var projectsExpanded = true
    }

    init(scope: V2ClientScope? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = scope.map { "afield.native.sidebar.projects.v1." + Data(($0.serverURL.absoluteString + "\n" + $0.accountID).utf8).base64EncodedString() }
        let saved = key.flatMap { defaults.data(forKey: $0) }.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        expandedProjects = saved.expandedProjects
        projectsExpanded = saved.projectsExpanded
    }

    private func persist() {
        guard let key, let value = try? JSONEncoder().encode(Saved(expandedProjects: expandedProjects, projectsExpanded: projectsExpanded)) else { return }
        defaults.set(value, forKey: key)
    }
}
