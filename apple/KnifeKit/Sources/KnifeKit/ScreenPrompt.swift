import Foundation

// ─── A menu Claude Code is showing on screen ───
// Permission prompts ("Bash command … Do you want to proceed? ❯ 1. Yes  2. …  Esc to
// cancel") never reach the transcript, so the chat views read them off the screen.
// A digit answers a numbered one at once (checked against Claude Code 2.1.278); one with
// no numbers takes arrows and Enter (`keys`).

public struct ScreenPrompt: Equatable, Sendable {
    public var title: String?
    public var body: [String]
    public var options: [String] // option n is options[n - 1]
    /// Set on a menu with no numbers (the "trust this folder?" check, 2.1.332): the option the
    /// ❯ is on, 0-based. Digits do nothing there; `keys` walks the arrow to the pick.
    public var cursor: Int?

    /// The option (1-based) a typed answer means: its number, or the start of exactly one
    /// option's text ("yes", "y", "no").
    public func option(for answer: String) -> Int? {
        let a = answer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let n = Int(a) { return options.indices.contains(n - 1) ? n : nil }
        let hits = options.indices.filter { !a.isEmpty && options[$0].lowercased().hasPrefix(a) }
        return hits.count == 1 ? hits[0] + 1 : nil
    }

    /// What to type to pick option `n` (1-based) — one string per keypress; a menu wants them
    /// ~150 ms apart or it reads the burst as one unknown key.
    public func keys(picking n: Int) -> [String] {
        guard let cursor else { return ["\(n)"] }
        let d = n - 1 - cursor
        return Array(repeating: d > 0 ? "\u{1b}[B" : "\u{1b}[A", count: abs(d)) + ["\r"]
    }

    /// A multi-select question: digits toggle "[ ] …" boxes, and its Submit row has no number.
    /// → (`multiSelectSubmit`) moves on from wherever the cursor is — to the next question, or
    /// the numbered "Submit answers" review (checked against Claude Code 2.1.278).
    public var multiSelect: Bool { options.contains { $0.hasPrefix("[ ] ") || $0.hasPrefix("[✔] ") } }
    public static let multiSelectSubmit = "\u{1b}[C"

    /// The menu at the bottom of `screen`, if one is up: numbered options 1…n (n ≥ 2) just
    /// above an "Esc to …" footer, under a ─── rule — or rows with no numbers, one under the ❯,
    /// above an "Enter to confirm · Esc to …" footer.
    public static func parse(_ screen: String) -> ScreenPrompt? {
        var lines = screen.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "\u{00a0}", with: " ") }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        // 2.1.308 draws the "Submit answers" review with no footer; its menu is the last thing on screen
        let reviewTail = lines.count >= 2 && lines[lines.count - 2].contains("1. Submit answers")
        guard let footer = reviewTail ? lines.count : lines.indices.last(where: { lines[$0].contains("Esc to ") }),
              footer >= lines.count - 3 else { return nil }
        let options: [String]
        var cursor: Int?
        var i = footer - 1 // ends on the menu's first row
        if !reviewTail, lines[footer].contains("Enter to confirm"), let m = unnumbered(lines, above: footer) {
            options = m.options; cursor = m.cursor; i = m.top
        } else {
            var opts: [Int: String] = [:]
            while i >= 0 {
                if let m = lines[i].firstMatch(of: numbered), let n = Int(m.1) {
                    opts[n] = String(m.2)
                    if n == 1 { break }
                }
                i -= 1
            }
            guard i >= 0, opts.count >= 2, Set(opts.keys) == Set(1...opts.count) else { return nil }
            options = (1...opts.count).map { opts[$0]! }
        }
        var block: [String] = []
        var j = i - 1
        while j >= 0, !isRule(lines[j]) {
            let t = lines[j].trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { block.insert(t, at: 0) }
            j -= 1
        }
        return ScreenPrompt(title: block.first, body: Array(block.dropFirst()), options: options, cursor: cursor)
    }

    private static let numbered = #/^\s*(?:❯\s*)?(\d{1,2})\.\s+(.*\S)/#

    /// A menu with no numbers: the run of lines just above the footer, exactly one of them under the ❯.
    private static func unnumbered(_ lines: [String], above footer: Int) -> (options: [String], cursor: Int, top: Int)? {
        var k = footer - 1
        while k >= 0, lines[k].trimmingCharacters(in: .whitespaces).isEmpty { k -= 1 }
        var rows: [String] = []
        while k >= 0, case let t = lines[k].trimmingCharacters(in: .whitespaces), !t.isEmpty, !isRule(t) {
            rows.insert(t, at: 0); k -= 1
        }
        let at = rows.indices.filter { rows[$0].hasPrefix("❯") }
        guard rows.count >= 2, at.count == 1, !rows.contains(where: { $0.firstMatch(of: numbered) != nil }) else { return nil }
        rows[at[0]] = String(rows[at[0]].dropFirst()).trimmingCharacters(in: .whitespaces)
        return (rows, at[0], k + 1)
    }

    private static func isRule(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.count >= 10 && t.allSatisfy { $0 == "─" }
    }
}
