import Foundation

/// Which models the user pinned in the model list, and when each was last
/// chosen there (pp 2026-12-07: "用过的排序自然就靠前", plus a pin to keep a
/// favourite on top).
///
/// Device-local and keyed by model id alone: ids differ between runtimes
/// (Claude Code and Codex never share one), and the same model under two
/// agents sharing its pin is what a user would expect. A model the catalog
/// drops keeps its entry harmlessly until `maxRecent` trims it.
@MainActor
enum ModelPickerMemory {
    private static let recentKey = "afield.native.model-picker.recent.v1"
    private static let pinnedKey = "afield.native.model-picker.pinned.v1"
    private static let maxRecent = 64

    /// Written only on an explicit choice the server accepted — the same
    /// moment `RuntimeSelectionMemoryStore` records one — never on a refresh
    /// or fallback.
    static func markUsed(_ modelID: String, at now: Date = Date(),
                         defaults: UserDefaults = .standard) {
        guard !modelID.isEmpty else { return }
        var stored = recentUses(defaults: defaults)
        stored[modelID] = now.timeIntervalSince1970
        if stored.count > maxRecent {
            stored = Dictionary(uniqueKeysWithValues:
                stored.sorted { $0.value > $1.value }.prefix(maxRecent).map { ($0.key, $0.value) })
        }
        defaults.set(stored, forKey: recentKey)
    }

    static func pinnedIDs(defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: pinnedKey) ?? [])
    }

    static func setPinned(_ pinned: Bool, modelID: String,
                          defaults: UserDefaults = .standard) {
        guard !modelID.isEmpty else { return }
        var ids = defaults.stringArray(forKey: pinnedKey) ?? []
        ids.removeAll { $0 == modelID }
        if pinned { ids.append(modelID) }
        defaults.set(ids, forKey: pinnedKey)
    }

    /// Pinned first, then most recently chosen, then never chosen in the
    /// order given. Within pinned the same recency rule applies.
    static func ordered(_ ids: [String], pinned: Set<String>,
                        defaults: UserDefaults = .standard) -> [String] {
        let recent = recentUses(defaults: defaults)
        return ids.enumerated().sorted { a, b in
            let pa = pinned.contains(a.element), pb = pinned.contains(b.element)
            if pa != pb { return pa }
            let ra = recent[a.element] ?? -1, rb = recent[b.element] ?? -1
            if ra != rb { return ra > rb }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Sign-out clears it with the other per-device settings.
    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: recentKey)
        defaults.removeObject(forKey: pinnedKey)
    }

    private static func recentUses(defaults: UserDefaults) -> [String: Double] {
        defaults.dictionary(forKey: recentKey) as? [String: Double] ?? [:]
    }
}
