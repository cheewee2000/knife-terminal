import Foundation

/// The session list's sections, on the Mac's sidebar and the phone alike, in the order drawn:
/// sessions waiting on you, sessions working, ones worked in during the last day, the rest.
/// (From Eddie's fork: needs input / working / ready / active / dormant, with ready under needs you.)
public enum SessionGroup: String, CaseIterable, Sendable {
    case needsYou = "needs you", working, active, dormant

    public static let activeWindow: TimeInterval = 24 * 60 * 60

    /// `lastActive`: the last time it was typed into or its agent started or ended a turn. Looking at it does not count.
    public static func of(needsYou: Bool, working: Bool, lastActive: Date?, now: Date = Date()) -> SessionGroup {
        if needsYou { return .needsYou }
        if working { return .working }
        if let t = lastActive, now.timeIntervalSince(t) < activeWindow { return .active }
        return .dormant
    }

    /// `items` split into the groups that have any, each keeping the order it came in (the
    /// dragged one). `held`: where each stood when the pointer came onto the list, so a row
    /// does not move out from under a click; an item not in it is placed the live way.
    public static func sections<T, ID: Hashable>(_ items: [T], id: (T) -> ID, held: [ID: SessionGroup] = [:],
                                                 group: (T) -> SessionGroup) -> [(group: SessionGroup, items: [T])] {
        let by = Dictionary(grouping: items) { held[id($0)] ?? group($0) }
        return allCases.compactMap { g in by[g].map { (g, $0) } }
    }

    // The folded groups, kept as one comma-separated default ("dormant" to begin with).
    public static func folded(_ raw: String) -> Set<SessionGroup> { Set(raw.split(separator: ",").compactMap { SessionGroup(rawValue: String($0)) }) }
    public static func toggled(_ g: SessionGroup, in raw: String) -> String {
        var set = folded(raw)
        if !set.insert(g).inserted { set.remove(g) }
        return allCases.filter(set.contains).map(\.rawValue).joined(separator: ",")
    }

    /// When a Claude transcript last had a message, from its tail. Only user and assistant lines
    /// count: reopening a session appends others, so the file's own date says nothing.
    public static func lastMessage(inTail tail: String) -> Date? {
        for line in tail.split(separator: "\n").reversed()
        where line.contains("\"type\":\"user\"") || line.contains("\"type\":\"assistant\"") {
            guard let r = line.range(of: "\"timestamp\":\"[^\"]+\"", options: .regularExpression) else { continue }
            let stamp = String(line[r].dropFirst(13).dropLast())
            if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp) { return d }
        }
        return nil
    }

    // `lastActive` rides in the Tab record's `order` (minutes since 1970 × 1000 + position): the
    // Production schema takes no new field without a deploy, and `updatedAt` has to stay the time
    // of the last publish (the catch-up query runs on it). A build older than 1.4.61 reads the
    // whole number as the position, which only sorts its unarranged tabs by when they were last used.
    public static func pack(order: Int, lastActive: Date?) -> Int {
        let o = max(0, min(order, 999))
        guard let t = lastActive else { return o }
        return Int(t.timeIntervalSince1970 / 60) * 1000 + o
    }
    public static func unpack(_ raw: Int) -> (order: Int, lastActive: Date?) {
        raw < 1000 ? (raw, nil) : (raw % 1000, Date(timeIntervalSince1970: Double(raw / 1000) * 60))
    }
}
