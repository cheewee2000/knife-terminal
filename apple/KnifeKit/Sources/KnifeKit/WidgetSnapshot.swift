import Foundation

/// What the iOS widget shows. The phone app writes it to the app group after every sync that
/// changes it; the widget extension only reads it — it never talks to iCloud itself.
public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public struct Tab: Codable, Equatable, Sendable, Identifiable {
        public var id: String // the tab's record name: knife://tab/<id> opens it
        public var title: String
        public var working: Bool
        public var attention: Bool
    }
    public var tabs: [Tab]     // waiting first, then working, then the rest, each in the phone's order
    public var bars: [UsageBar]
    public var at: Date

    public static let group = "group.com.cwandt.knifeterminal"
    private static let key = "widgetSnapshot"

    public init(tabs: [MirroredTab], at: Date = Date()) {
        func rank(_ t: MirroredTab) -> Int { t.attention ? 0 : t.working ? 1 : 2 }
        self.tabs = tabs.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map { Tab(id: $0.element.id, title: $0.element.title, working: $0.element.working, attention: $0.element.attention) }
        // the statusline's bars ride on each tab's screen: the freshest screen that has any
        bars = tabs.sorted { $0.updatedAt > $1.updatedAt }.lazy.map { UsageBar.parse($0.styled) }.first { !$0.isEmpty } ?? []
        self.at = at
    }

    public var waiting: Int { tabs.filter(\.attention).count }
    public var working: Int { tabs.filter { $0.working && !$0.attention }.count }
    /// "2 waiting", else "1 working", else "idle" — the one thing the widget is for.
    public var summary: String {
        waiting > 0 ? "\(waiting) waiting" : working > 0 ? "\(working) working" : tabs.isEmpty ? "no tabs" : "idle"
    }

    public static func load() -> WidgetSnapshot? {
        UserDefaults(suiteName: group)?.data(forKey: key).flatMap { try? JSONDecoder().decode(WidgetSnapshot.self, from: $0) }
    }

    /// Stores it; false when nothing but the time changed, so the caller spends no widget reload on it.
    @discardableResult
    public func save() -> Bool {
        if let old = Self.load(), old.tabs == tabs, old.bars == bars { return false }
        guard let data = try? JSONEncoder().encode(self) else { return false }
        UserDefaults(suiteName: Self.group)?.set(data, forKey: Self.key)
        return true
    }

    /// The widget gallery's stand-in.
    public static var sample: WidgetSnapshot {
        var s = WidgetSnapshot(tabs: [])
        s.tabs = [Tab(id: "1", title: "Knife Terminal", working: false, attention: true),
                  Tab(id: "2", title: "cadgang", working: true, attention: false),
                  Tab(id: "3", title: "travel", working: false, attention: false)]
        s.bars = [UsageBar(label: "5h", pct: 42, reset: "2h30m"), UsageBar(label: "wk", pct: 13, reset: nil)]
        return s
    }
}
