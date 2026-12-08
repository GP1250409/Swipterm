import GhosttyTerminal

nonisolated struct KeyboardShortcutOrder: Codable, Equatable, Sendable {
    enum Page: String, CaseIterable, Identifiable, Hashable {
        case standard
        case function

        var id: Self { self }

        var defaultKeys: [String] {
            switch self {
            case .standard:
                [KeyboardShortcutOrder.expandDetailsKey] + TerminalInputAccessoryItem.defaultItems.compactMap(\.title)
            case .function:
                [KeyboardShortcutOrder.expandDetailsKey] + (1 ... 12).map { "F\($0)" }
            }
        }
    }

    static let expandDetailsKey = "Ctrl+O"

    var standard: [String] = []
    var function: [String] = []

    func keys(on page: Page) -> [String] {
        let defaults = page.defaultKeys
        let known = Set(defaults)
        let saved = page == .standard ? standard : function
        var seen: Set<String> = []
        // Ignore stale/duplicate entries, and append keys added by future versions.
        return (saved + defaults).filter { known.contains($0) && seen.insert($0).inserted }
    }

    mutating func setKeys(_ keys: [String], on page: Page) {
        switch page {
        case .standard: standard = keys
        case .function: function = keys
        }
    }
}
