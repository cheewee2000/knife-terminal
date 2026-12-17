import Foundation

/// Keystrokes as something to read: what was typed into another Mac's session, shown here until
/// that Mac's screen comes back with it. Delete takes a character off, as it will over there.
public enum KeyEcho {
    private static let names = ["\r": "⏎", "\n": "⏎", "\t": "⇥", "\u{1b}": "esc", "\u{1b}\r": "⇧⏎", "\u{1b}[Z": "⇧⇥",
                                "\u{1b}[A": "↑", "\u{1b}[B": "↓", "\u{1b}[C": "→", "\u{1b}[D": "←",
                                "\u{1b}OA": "↑", "\u{1b}OB": "↓", "\u{1b}OC": "→", "\u{1b}OD": "←"]

    public static func text(_ keys: [String]) -> String {
        var out: [String] = []
        for key in keys {
            if let name = names[key] { out.append(name); continue }
            if key.hasPrefix("\u{1b}"), !key.hasPrefix("\u{1b}[200~") { continue } // a report or a chord with no name
            for c in key.replacingOccurrences(of: "\u{1b}[200~", with: "").replacingOccurrences(of: "\u{1b}[201~", with: "") {
                if c == "\u{7f}" { if let l = out.last, l.count == 1, !names.values.contains(l) { out.removeLast() } else { out.append("⌫") } }
                else if let name = names[String(c)] { out.append(name) }
                else if let v = c.unicodeScalars.first?.value, v < 0x20 { out.append("^" + String(UnicodeScalar(UInt8(v + 64)))) }
                else { out.append(String(c)) }
            }
        }
        return out.joined()
    }
}
