import Foundation

// The Mac's statusline draws usage-limit bars like "5h ████░░░░░░ 42% (2h30m)"
// in the terminal footer. They ride along in the mirrored screen, so the phone
// and the Mac's chat view lift them back out and render native progress bars.
public struct UsageBar: Identifiable, Sendable, Equatable, Codable {
    public let label: String
    public let pct: Int
    public let reset: String?
    public var id: String { label }

    public var title: String {
        switch label {
        case "5h": return "session · 5 hour window"
        case "wk": return "week · all models"
        default: return "week · \(label)"
        }
    }

    public static func parse(_ styled: Data) -> [UsageBar] {
        guard let screen = StyledScreen.decode(styled) else { return [] }
        let pattern = #/(\S+) ([█░]{10}) (\d{1,3})%(?: \(([^)]+)\))?/#
        var byLabel: [String: UsageBar] = [:]
        var order: [String] = []
        for line in screen.lines {
            let text = line.map(\.t).joined()
            for m in text.matches(of: pattern) {
                let label = String(m.1)
                let bar = UsageBar(label: label, pct: min(100, Int(m.3) ?? 0),
                                   reset: m.4.map(String.init))
                if byLabel[label] == nil { order.append(label) }
                byLabel[label] = bar
            }
        }
        return order.compactMap { byLabel[$0] }
    }
}

public enum UsageLimit {
    /// When the limit lifts, read from Claude Code's own line — "You've hit your Fable limit ·
    /// resets 11pm (America/New_York)", or "… resets Nov 28 at 1pm (Asia/Seoul)" for one that
    /// is days off: the next time that zone's clock reads it. nil when the text names no time.
    public static func resetDate(in text: String, now: Date = Date()) -> Date? {
        let pattern = #/limit.*resets (?:([A-Z][a-z]{2}) (\d{1,2}) at )?(\d{1,2})(?::(\d{2}))? ?(am|pm) \(([^)]+)\)/#
        guard let m = text.firstMatch(of: pattern), let zone = TimeZone(identifier: String(m.6)),
              let hour = Int(m.3) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        var want = DateComponents(hour: hour % 12 + (m.5 == "pm" ? 12 : 0), minute: m.4.flatMap { Int($0) } ?? 0, second: 0)
        if let month = m.1, let day = m.2.flatMap({ Int($0) }),
           let i = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"].firstIndex(of: String(month)) {
            want.month = i + 1; want.day = day
        }
        // a minute's slack: "resets 11pm" read at 11:00:20 means now, not tomorrow
        return cal.nextDate(after: now.addingTimeInterval(-60), matching: want, matchingPolicy: .nextTime)
    }
}
