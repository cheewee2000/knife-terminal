import AppKit
import Quartz
import SwiftTerm
import KnifeKit

func shellQuote(_ p: String) -> String {
    if p.range(of: "^[A-Za-z0-9_/.\\-]+$", options: .regularExpression) != nil { return p }
    return "'" + p.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// SwiftTerm terminal wired to a local login shell, with taps for the ring
/// buffer (iOS mirroring), bell, and user typing (clears working/attention).
final class KnifeTermView: LocalProcessTerminalView {
    var onOutput: (() -> Void)?      // raw pty output landed (already in `ring`)
    var onBell: (() -> Void)?
    var onUserInput: (() -> Void)?   // real typing, not ESC[-prefixed reports
    var remoteSend: ((ArraySlice<UInt8>) -> Void)? // set on a guest tab: typing goes to the host, there's no local process
    let ring = OutputRingBuffer()
    private var findBarWatch: NSKeyValueObservation?

    // Find matches render as the selection, and the theme's subtle selection
    // tint is too faint to spot. Swap in a loud highlight while the find bar
    // is up; SwiftTerm keeps its bar private, so locate it by class name and
    // track visibility via KVO.
    private(set) var findBarVisible = false

    // SwiftTerm's find doesn't reliably scroll the match into view, so reveal
    // it ourselves: every match lands as a selection change while the bar is up.
    override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        guard findBarVisible, selection.active else { return }
        let row = min(selection.start.row, selection.end.row)
        let top = source.getTopVisibleRow()
        if row < top || row >= top + source.rows {
            scrollTo(row: max(0, row - source.rows / 2))
        }
    }

    override func performTextFinderAction(_ sender: Any?) {
        super.performTextFinderAction(sender)
        guard findBarWatch == nil,
              let bar = subviews.first(where: { String(describing: type(of: $0)).contains("FindBar") })
        else { return }
        findBarWatch = bar.observe(\.isHidden, options: [.initial]) { [weak self] bar, _ in
            let hidden = bar.isHidden
            DispatchQueue.main.async {
                guard let self else { return }
                self.findBarVisible = !hidden
                let theme = AppModel.shared.theme
                self.selectedTextBackgroundColor = hidden ? theme.selectionTint : theme.findHighlight
                self.needsDisplay = true
            }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        bellStyle = .none // we run our own attention/chime logic
        registerForDraggedTypes([.fileURL])
        installKeyMonitor()
        installMouseMonitor()
    }

    required init?(coder: NSCoder) { fatalError() }

    // ─── Keep scrollback across an agent switch ───
    // A freshly started agent opens with erase-screen / erase-scrollback (ESC[2J, ESC[3J), which wipes
    // what the previous agent left in the tab. While `keepScrollback` is on, ESC[3J is dropped and
    // ESC[2J scrolls the visible rows into scrollback (newlines, then home) instead of destroying them.
    var keepScrollback = false
    private var pendingErase: [UInt8] = []

    private func keepHistory(_ slice: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        guard keepScrollback || !pendingErase.isEmpty else { return slice }
        let data = pendingErase + slice; pendingErase = []
        let seqs: [[UInt8]] = [Array("\u{1b}[2J".utf8), Array("\u{1b}[3J".utf8)]
        var out: [UInt8] = []; out.reserveCapacity(data.count)
        var i = 0
        while i < data.count {
            if data[i] == 0x1b {
                if let s = seqs.first(where: { data.count - i >= $0.count && Array(data[i..<(i + $0.count)]) == $0 }) {
                    if s[2] == UInt8(ascii: "2"), !getTerminal().isCurrentBufferAlternate {
                        out += [UInt8](repeating: 0x0a, count: getTerminal().rows) + Array("\u{1b}[H".utf8)
                    }
                    i += s.count; continue
                }
                let tail = Array(data[i...]) // a sequence split across chunks
                if tail.count < 4, seqs.contains(where: { Array($0.prefix(tail.count)) == tail }) { pendingErase = tail; break }
            }
            out.append(data[i]); i += 1
        }
        return out[...]
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        let data = filterForUserStyle(keepHistory(slice))
        ring.append(data)
        super.dataReceived(slice: data)
        DispatchQueue.main.async { [weak self] in
            self?.onOutput?()
            self?.scheduleLinkScan()
        }
    }

    // ─── User style: rewrite SGR sequences in the pty stream ───
    // SwiftTerm derives its bold face internally with no way to opt out, so a
    // no-bold user style is enforced on the data itself: bold params are
    // dropped and grey 256/truecolor foregrounds lifted before the terminal
    // (or the iOS mirror, which reads the terminal's state) ever sees them.
    // Set from ThemeManager.style(terminal:); read on the pty feed thread.
    var stripBold = false
    var stripGrey = false
    var greyLiftFg: (r: UInt8, g: UInt8, b: UInt8) = (0xec, 0xec, 0xea)
    private var pendingCSI: [UInt8] = [] // tail of a chunk-split CSI sequence

    private func filterForUserStyle(_ slice: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        guard stripBold || stripGrey else {
            if pendingCSI.isEmpty { return slice }
            defer { pendingCSI = [] }
            return (pendingCSI + slice)[...] // filter just turned off: flush the tail
        }
        var data = pendingCSI; pendingCSI = []
        data.append(contentsOf: slice)
        var out: [UInt8] = []; out.reserveCapacity(data.count)
        var i = 0
        while i < data.count {
            guard data[i] == 0x1b, i + 1 >= data.count || data[i + 1] == UInt8(ascii: "[") else {
                out.append(data[i]); i += 1; continue
            }
            var j = i + 2 // find the CSI final byte (0x40–0x7e)
            while j < data.count, !(0x40...0x7e).contains(data[j]) { j += 1 }
            if j >= data.count {
                if data.count - i <= 64 { pendingCSI = Array(data[i...]) } // finish next chunk
                else { out.append(contentsOf: data[i...]) } // too long for SGR; give up on it
                break
            }
            if data[j] == UInt8(ascii: "m") {
                out.append(contentsOf: rewriteSGR(data[(i + 2)..<j]))
            } else {
                out.append(contentsOf: data[i...j])
            }
            i = j + 1
        }
        return out[...]
    }

    /// Params of one SGR sequence in, rewritten full sequence (or nothing) out.
    private func rewriteSGR(_ params: ArraySlice<UInt8>) -> [UInt8] {
        let raw = String(decoding: params, as: UTF8.self)
        let passthrough = Array("\u{1b}[".utf8) + params + [UInt8(ascii: "m")]
        guard raw.allSatisfy({ $0.isNumber || $0 == ";" }) else { return passthrough } // colon forms etc.
        let toks = raw.components(separatedBy: ";")
        var out: [String] = []
        var i = 0
        while i < toks.count {
            let t = toks[i]
            let n = Int(t)
            // extended color: 38/48/58 introduce 5;n or 2;r;g;b arguments
            if let n, n == 38 || n == 48 || n == 58, i + 1 < toks.count, let mode = Int(toks[i + 1]) {
                if mode == 5, i + 2 < toks.count {
                    if n == 38, stripGrey, let c = Int(toks[i + 2]), Self.isGrey256(c) {
                        out += liftedFgToks()
                    } else {
                        out += toks[i...i + 2]
                    }
                    i += 3; continue
                }
                if mode == 2, i + 4 < toks.count {
                    if n == 38, stripGrey, let r = Int(toks[i + 2]), let g = Int(toks[i + 3]), let b = Int(toks[i + 4]),
                       (0...255).contains(r), (0...255).contains(g), (0...255).contains(b),
                       TermTheme.isGrey(UInt8(r), UInt8(g), UInt8(b)) {
                        out += liftedFgToks()
                    } else {
                        out += toks[i...i + 4]
                    }
                    i += 5; continue
                }
                out.append(t); i += 1; continue
            }
            // SGR dim (2) passes through untouched: ghost text — suggested
            // commands in Claude Code's input row — relies on it to read as
            // secondary. Only explicitly-grey colors get lifted.
            if stripBold, n == 1 { i += 1; continue } // bold on
            out.append(t); i += 1
        }
        if out.isEmpty { return [] } // sequence only set bold: drop it whole
        return Array("\u{1b}[".utf8) + Array(out.joined(separator: ";").utf8) + [UInt8(ascii: "m")]
    }

    private func liftedFgToks() -> [String] {
        ["38", "2", String(greyLiftFg.r), String(greyLiftFg.g), String(greyLiftFg.b)]
    }

    /// 256-color greys: the grey ramp below near-white, and the color cube's
    /// grey diagonal (95/135/175 levels). 0–15 map to the installed palette,
    /// which ThemeManager already lifts.
    private static func isGrey256(_ n: Int) -> Bool {
        (232...252).contains(n) || n == 59 || n == 102 || n == 145 || n == 188
    }

    override func scrolled(source: TerminalView, position: Double) {
        super.scrolled(source: source, position: position)
        scheduleLinkScan()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleLinkScan()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        scheduleLinkScan()
    }

    override nonisolated func bell(source: Terminal) {
        DispatchQueue.main.async { [weak self] in self?.onBell?() }
    }

    // Editing chords (TerminalView.keyDown isn't open, so a local monitor):
    //   Shift+Enter        newline instead of submit (ESC CR, Claude Code's binding)
    //   ⌃Delete / ⌘Delete  delete the whole input line (^E ^U)
    //   Delete w/selection erase the highlighted text on the input row
    //   typing / ⌘V w/selection  replace it
    private var keyMonitor: Any?

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window,
                  self.window?.firstResponder === self else { return event }
            return self.handleKey(event)
        }
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        let mods = event.modifierFlags.intersection([.shift, .command, .control, .option])
        if event.keyCode == 36, mods == [.shift] {
            send(txt: "\u{1b}\r")
            onUserInput?()
            return nil
        }
        if event.keyCode == 51, mods == [.control] || mods == [.command] {
            send(txt: "\u{05}\u{15}") // end-of-line, then kill-to-start
            onUserInput?()
            return nil
        }
        if event.keyCode == 51, mods.isEmpty, selection.active {
            deleteSelection()
            return nil
        }
        // Typing (or ⌘V) over a highlight replaces it, as in any text field: erase, then let the key through.
        if selection.active {
            let typed = mods.subtracting(.shift).isEmpty && (event.characters?.unicodeScalars.first).map {
                $0.value >= 0x20 && $0.value != 0x7f && !(0xF700...0xF8FF).contains($0.value) } == true // not control or function keys
            if typed || (event.keyCode == 9 && mods == [.command]) { deleteSelection() }
        }
        return event
    }

    /// Backspace with a highlight: walk the cursor to the end of the selection
    /// and erase it. Only works on the cursor's own (input) row — a terminal
    /// can't edit rows the program isn't editing.
    private func deleteSelection() {
        defer { selectNone() }
        guard !selection.isMultiLine else { return }
        let t = getTerminal()
        let row = selection.start.row - t.getTopVisibleRow()
        let cur = t.getCursorLocation()
        guard row == cur.y else { return }
        let startCol = min(selection.start.col, selection.end.col)
        let endCol = max(selection.start.col, selection.end.col)
        var seq = ""
        let dc = (endCol + 1) - cur.x
        let steps = characters(onRow: row, from: min(cur.x, endCol + 1), to: max(cur.x, endCol + 1))
        if dc != 0 { seq += String(repeating: dc < 0 ? "\u{1b}[D" : "\u{1b}[C", count: min(steps, 400)) }
        seq += String(repeating: "\u{7f}", count: min(characters(onRow: row, from: startCol, to: endCol + 1), 400))
        send(txt: seq)
        onUserInput?()
    }

    /// Characters in columns [from, to) of a screen row. Arrow keys and Delete act on
    /// characters, and a wide one (CJK, emoji) fills two cells: counting cells would
    /// overshoot by one per wide character.
    private func characters(onRow row: Int, from: Int, to: Int) -> Int {
        guard let line = getTerminal().getLine(row: row) else { return max(0, to - from) }
        return (max(0, from)..<min(to, getTerminal().cols)).filter { line[$0].width != 0 }.count
    }

    // Plain-click link opening runs on a local monitor, not the mouseUp
    // override — clicks never reached the override in practice (cause unknown;
    // the monitor sees every event before dispatch, same as the key monitor).
    private var mouseMonitor: Any?
    private var lastOpenedEventTimestamp: TimeInterval = -1

    private func installMouseMonitor() {
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            let p = self.convert(event.locationInWindow, from: nil)
            guard self.bounds.contains(p) else { return event }
            if event.type == .leftMouseDown {
                self.downPoint = p
                return event
            }
            // No mouse-reporting check here: even when the TUI owns the mouse
            // (Claude Code turns reporting on), a click ON a link opens it —
            // that's the whole point. Non-link clicks fall through untouched.
            guard event.clickCount == 1,
                  hypot(p.x - self.downPoint.x, p.y - self.downPoint.y) <= 3,
                  event.modifierFlags.intersection([.command, .control, .shift]).isEmpty
            else { return event }
            let (col, row) = self.cellHit(p)
            guard self.scrolledBack || row != self.getTerminal().getCursorLocation().y else { return event }
            self.rescanLinks()
            if let link = self.linkAt(col: col, row: row) {
                self.lastOpenedEventTimestamp = event.timestamp
                self.openLink(link.url, lineRef: link.lineRef, reveal: event.modifierFlags.contains(.option))
            }
            return event
        }
    }

    deinit {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        if let m = mouseMonitor { NSEvent.removeMonitor(m) }
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        // Focus in/out reports, mouse events, and query responses arrive here
        // too (all ESC-prefixed) — only real typing clears working/attention.
        if data.first != 0x1b { DispatchQueue.main.async { [weak self] in self?.onUserInput?() } }
        if let remoteSend { remoteSend(data); return }
        super.send(source: source, data: data)
    }

    /// Keys one at a time, 150 ms apart — a menu reads a burst as one unknown key — and behind
    /// any typeLine, paste or press still going out, so input keeps the order it was given in.
    func press(_ seqs: [String]) {
        let start = max(0, typeFreeAt.timeIntervalSinceNow)
        for (i, s) in seqs.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + start + 0.15 * Double(i)) { [weak self] in self?.send(txt: s) }
        }
        typeFreeAt = Date().addingTimeInterval(start + 0.15 * Double(seqs.count))
    }

    /// Answer the menu on screen with its option `n` (1-based). A guest tab sends the digit and
    /// the Mac running the session presses the keys (SyncPublisher.consumePage): keys sent from
    /// here would not arrive a gap apart.
    func pick(_ n: Int, of p: ScreenPrompt) { press(remoteSend == nil ? p.keys(picking: n) : ["\(n)"]) }

    /// Type a line the way a person does, then Enter. Claude Code reads a fast burst of input as a
    /// paste — it tags it <pasted_content> for the model ("may not be the user's own words") and takes
    /// a CR inside it as a newline — so text goes out in 256-character writes 15 ms apart, newlines
    /// as Ctrl+J, Enter last. (Measured by Origin on 2.1.278: 512 chars per 20 ms stays typed.)
    func typeLine(_ text: String) {
        if let remoteSend { remoteSend(ArraySlice(Array((text + "\r").utf8))); return } // the host types it (SyncPublisher.consumeInputs)
        var t = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\t", with: "    ")
        t = String(String.UnicodeScalarView(t.unicodeScalars.filter { $0 == "\n" || ($0.value >= 0x20 && $0.value != 0x7f) }))
        if t.hasSuffix("\\") { t += " " }   // a backslash before Enter makes it a newline
        let chars = Array(t)
        let chunks = stride(from: 0, to: chars.count, by: 256).map { String(chars[$0..<min($0 + 256, chars.count)]) }
        // Lines queue behind one another: two started together (phone inputs arriving in
        // one batch) would otherwise both type first and then both press Enter.
        let start = max(0, typeFreeAt.timeIntervalSinceNow)
        for (i, c) in chunks.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + start + 0.015 * Double(i)) { [weak self] in self?.send(txt: c) }
        }
        let enter = start + 0.015 * Double(chunks.count) + 0.25
        DispatchQueue.main.asyncAfter(deadline: .now() + enter) { [weak self] in self?.send(txt: "\r") }
        typeFreeAt = Date().addingTimeInterval(enter + 0.05)
    }
    private var typeFreeAt = Date.distantPast // when the last typeLine's Enter will have gone out
    var typing: Bool { typeFreeAt > Date() }   // a typeLine, paste or press is still going out: a bare Enter queues behind it

    /// Paste text as one bracketed paste (no Enter), queued behind any typeLine in flight.
    func paste(_ text: String) {
        let s = getTerminal().bracketedPasteMode ? "\u{1b}[200~\(text)\u{1b}[201~" : text
        let start = max(0, typeFreeAt.timeIntervalSinceNow)
        DispatchQueue.main.asyncAfter(deadline: .now() + start) { [weak self] in self?.send(txt: s) }
        typeFreeAt = Date().addingTimeInterval(start + 0.3)
    }

    /// The visible screen as styled runs (colors, bold, …) for the iOS mirror.
    /// The screen as plain text, trailing blanks trimmed (the overseer reads this).
    func plainScreen() -> String {
        let t = getTerminal()
        var out: [String] = []
        for row in 0..<t.rows {
            guard let line = t.getLine(row: row) else { out.append(""); continue }
            var s = ""
            for col in 0..<t.cols {
                let cd = line[col]
                if cd.width == 0 { continue } // second cell of a wide character
                // CharData.getCharacter() turns anything stored out of line (emoji, clusters) into a space
                let ch = t.getCharacter(for: cd)
                s.append(ch == "\u{0}" ? " " : ch)
            }
            out.append(String(s.reversed().drop(while: { $0 == " " }).reversed()))
        }
        while out.last == "" { out.removeLast() }
        return out.joined(separator: "\n")
    }

    func styledScreen() -> Data {
        let t = getTerminal()
        var lines: [[TermRun]] = []
        for row in 0..<t.rows {
            guard let line = t.getLine(row: row) else { lines.append([]); continue }
            var runs: [TermRun] = []
            var text = ""
            var key: (f: Int?, g: Int?, s: Int?) = (nil, nil, nil)
            func flush() {
                if !text.isEmpty { runs.append(TermRun(t: text, f: key.f, g: key.g, s: key.s)); text = "" }
            }
            for col in 0..<t.cols {
                let cd = line[col]
                if cd.width == 0 { continue } // second cell of a wide character
                let a = cd.attribute
                var s = 0
                if a.style.contains(.bold) { s |= StyledScreen.styleBold }
                if a.style.contains(.dim) { s |= StyledScreen.styleDim }
                if a.style.contains(.italic) { s |= StyledScreen.styleItalic }
                if a.style.contains(.underline) { s |= StyledScreen.styleUnderline }
                if a.style.contains(.inverse) { s |= StyledScreen.styleInverse }
                let k = (Self.colorCode(a.fg), Self.colorCode(a.bg), s == 0 ? nil : s)
                if k != key { flush(); key = k }
                let ch = t.getCharacter(for: cd)
                text.append(ch == "\u{0}" ? " " : ch)
            }
            flush()
            // trim unstyled trailing blanks so lines don't carry cols of padding
            while let last = runs.last, last.g == nil,
                  last.t.trimmingCharacters(in: .whitespaces).isEmpty { runs.removeLast() }
            if var last = runs.popLast() {
                if last.g == nil { while last.t.hasSuffix(" ") { last.t.removeLast() } }
                runs.append(last)
            }
            lines.append(runs)
        }
        while let l = lines.last, l.isEmpty { lines.removeLast() }
        let at = t.getCursorLocation() // counted on the live screen, so it means nothing while scrolled back
        return StyledScreen(lines: lines, cursor: cursorShown && !scrolledBack ? [at.x, at.y] : nil).encoded()
    }

    // SwiftTerm keeps this to itself.
    // ponytail: a terminal reset shows the cursor without calling showCursor; right again at the next hide/show
    private var cursorShown = true
    override func showCursor(source: Terminal) { cursorShown = true; super.showCursor(source: source) }
    override func hideCursor(source: Terminal) { cursorShown = false; super.hideCursor(source: source) }

    private static func colorCode(_ c: Attribute.Color) -> Int? {
        switch c {
        case .defaultColor, .defaultInvertedColor: return nil
        case .ansi256(let code): return Int(code)
        case .trueColor(let r, let g, let b):
            return StyledScreen.trueColorFlag | Int(r) << 16 | Int(g) << 8 | Int(b)
        }
    }

    // Click near the cursor (no drag, no modifiers) → move the shell's cursor to
    // the clicked cell by sending arrow keys. Click-drag still selects, clicks far
    // from the cursor (scrollback / output) just focus, mouse-aware apps keep the
    // click for themselves.
    private var downPoint: NSPoint = .zero

    override func mouseDown(with event: NSEvent) {
        downPoint = convert(event.locationInWindow, from: nil)
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let dragged = hypot(p.x - downPoint.x, p.y - downPoint.y) > 3
        super.mouseUp(with: event)
        guard event.clickCount == 1, !dragged,
              event.modifierFlags.intersection([.command, .control, .shift]).isEmpty,
              !(allowMouseReporting && getTerminal().mouseMode != .off) // app owns the mouse
        else { return }
        // Link opening lives in the mouse monitor (which sees this same event
        // first); if it opened one, don't also walk the cursor to the click.
        if event.timestamp == lastOpenedEventTimestamp { return }
        let (col, row) = cellHit(p)
        placeCursor(col: col, row: row)
    }

    /// Cell metrics exactly as SwiftTerm computes them for hit testing.
    private func cellSize() -> (w: CGFloat, h: CGFloat) {
        let f = font
        let scale = max(window?.backingScaleFactor ?? 2, 1)
        let w = max(1, (f.advancement(forGlyph: f.glyph(withName: "W")).width * scale).rounded() / scale)
        let h = max(1, ceil(ceil(CTFontGetAscent(f) + CTFontGetDescent(f) + CTFontGetLeading(f)) * scale) / scale)
        return (w, h)
    }

    private func cellHit(_ p: NSPoint) -> (col: Int, row: Int) {
        let (w, h) = cellSize()
        return (Int(p.x / w), Int((frame.height - p.y) / h))
    }

    // ─── Links: URLs on screen are underlined and open on a plain click ───
    // We scan the visible screen ourselves (joining wrapped rows) so links
    // always LOOK like links — SwiftTerm only underlines while ⌘ is held.

    private struct ScreenLink {
        let url: URL
        var lineRef: String?  // "12" or "12:5" from a file.swift:12:5 reference
        let spans: [(row: Int, cols: Range<Int>)] // screen-relative rows
    }
    private var screenLinks: [ScreenLink] = []
    private let linkLayer = CAShapeLayer()
    private var linkScanPending = false
    static let urlDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private func scheduleLinkScan() {
        // a tab that isn't on screen has no links to show; it rescans when re-attached
        guard window != nil, !linkScanPending else { return }
        linkScanPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.linkScanPending = false
            self.rescanLinks()
        }
    }

    // Resolving a token stats the disk (a relative path tries every ancestor of
    // the cwd), and the same tokens are on screen scan after scan.
    // ponytail: whole cache dropped every 5s, so a file created just now links up to 5s late
    private var fileLinkCache: [String: (URL, String?, NSRange)?] = [:]
    private var linkLineCache: [String: [(URL, String?, NSRange, NSRange?)]] = [:] // logical line + the row below → its links
    private var fileLinkCacheAt = Date.distantPast
    private var fileLinkCacheCwd: String?

    private func rescanLinks() {
        guard let det = Self.urlDetector else { return }
        refreshCwdIfStale()
        if fileLinkCacheCwd != cachedCwd || Date().timeIntervalSince(fileLinkCacheAt) > 5 {
            fileLinkCache.removeAll(keepingCapacity: true)
            linkLineCache.removeAll(keepingCapacity: true)
            fileLinkCacheAt = Date()
            fileLinkCacheCwd = cachedCwd
        }
        let t = getTerminal()
        var found: [ScreenLink] = []
        var rowChars: [Int: (text: String, cols: [Int])] = [:] // one row's text, and the column of each utf16 unit
        func chars(_ r: Int) -> (text: String, cols: [Int])? {
            if let c = rowChars[r] { return c }
            guard r < t.rows, let line = t.getLine(row: r) else { return nil }
            var text = ""
            var cols: [Int] = []
            for col in 0..<t.cols {
                var ch = t.getCharacter(for: line[col])
                if ch == "\u{0}" { ch = " " }
                text.append(ch)
                for _ in 0..<String(ch).utf16.count { cols.append(col) }
            }
            rowChars[r] = (text, cols)
            return (text, cols)
        }
        var row = 0
        while row < t.rows {
            guard t.getLine(row: row) != nil else { row += 1; continue }
            // one logical line = this row plus following wrapped rows
            var text = ""
            var cellOfUnit: [Int] = [] // utf16 offset → cell ordinal in group
            var rows: [Int] = []
            repeat {
                guard let c = chars(row) else { break }
                let base = rows.count * t.cols
                rows.append(row)
                text += c.text
                cellOfUnit += c.cols.map { base + $0 }
                row += 1
            } while row < t.rows && (t.getLine(row: row)?.isWrapped ?? false)
            let below = chars(row) // where an agent's own word-wrap continues a path

            let ns = text as NSString
            func spansFor(_ range: NSRange) -> [(row: Int, cols: Range<Int>)] {
                guard range.length > 0, range.location < cellOfUnit.count else { return [] }
                let startCell = cellOfUnit[range.location]
                let endCell = cellOfUnit[min(range.location + range.length, cellOfUnit.count) - 1]
                var spans: [(row: Int, cols: Range<Int>)] = []
                var c = startCell
                while c <= endCell {
                    let rowEnd = min(endCell, (c / t.cols) * t.cols + t.cols - 1)
                    spans.append((row: rows[c / t.cols], cols: (c % t.cols)..<(rowEnd % t.cols) + 1))
                    c = rowEnd + 1
                }
                return spans
            }

            // Most lines are the same text scan after scan (only the spinner line
            // moves), so the detector runs once per distinct line, not once per scan.
            let hits: [(URL, String?, NSRange, NSRange?)]
            let key = text + "\n" + (below?.text ?? "")
            if let cached = linkLineCache[key] { hits = cached } else {
                var fresh: [(URL, String?, NSRange, NSRange?)] = []
                for m in det.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) {
                    if let url = m.url { fresh.append((url, nil, m.range, nil)) }
                }
                fresh += Self.fileLinks(in: text, below: below?.text, skipping: fresh.map(\.2)) { candidate in
                    if let hit = self.fileLinkCache[candidate] { return hit }
                    let resolved = Self.fileLink(token: candidate, at: NSRange(location: 0, length: (candidate as NSString).length), cwd: self.cachedCwd)
                    self.fileLinkCache.updateValue(resolved, forKey: candidate) // nil is cached too: most tokens are not paths
                    return resolved
                }
                linkLineCache[key] = fresh
                hits = fresh
            }
            for (url, lineRef, range, rangeBelow) in hits {
                var spans = spansFor(range)
                guard !spans.isEmpty else { continue }
                if let r = rangeBelow, let b = below, r.length > 0, NSMaxRange(r) <= b.cols.count {
                    spans.append((row: row, cols: b.cols[r.location]..<b.cols[NSMaxRange(r) - 1] + 1))
                }
                found.append(ScreenLink(url: url, lineRef: lineRef, spans: spans))
            }
        }
        screenLinks = found
        refreshLinkOverlay()
    }

    /// The links a click would open right now, for the `tab links` socket verb.
    func linkSummary() -> String {
        rescanLinks()
        return screenLinks.flatMap { l in
            l.spans.map { "\($0.row) \($0.cols.lowerBound)-\($0.cols.upperBound) \(l.url.absoluteString)\(l.lineRef.map { ":" + $0 } ?? "")" }
        }.joined(separator: "\n")
    }

    // ─── File paths: underlined like URLs, click shows them in Finder ───

    static let tokenRegex = try! NSRegularExpression(pattern: #"\S+"#)

    /// Every file path in `text`: a range in `text`, plus — for a path that continues on the
    /// row below — a range in `below`. A token that starts an absolute path is extended over
    /// the tokens after it and the longest run that exists on disk wins, so a path with
    /// spaces ("/Applications/Knife Terminal.app") links as one. `below` is the next screen
    /// row: an agent word-wraps its own output, which breaks such a path at one of its spaces.
    // ponytail: absolute paths only, 12 tokens, one wrapped row; a relative path with spaces
    // or a path wrapped twice links in pieces or not at all
    static func fileLinks(in text: String, below: String? = nil, skipping claimed: [NSRange] = [],
                          resolve: (String) -> (URL, String?, NSRange)?) -> [(URL, String?, NSRange, NSRange?)] {
        let ns = text as NSString
        let tokens = tokenRegex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length)).map(\.range)
            .filter { r in !claimed.contains { NSIntersectionRange($0, r).length > 0 } }
        let belowNS = (below ?? "") as NSString
        let belowTokens = tokenRegex.matches(in: below ?? "", options: [], range: NSRange(location: 0, length: belowNS.length)).prefix(12).map(\.range)
        var out: [(URL, String?, NSRange, NSRange?)] = []
        var i = 0
        while i < tokens.count {
            let start = tokens[i].location
            let token = ns.substring(with: tokens[i])
            var hit: (URL, String?, NSRange, NSRange?)?
            var used = i
            if let f = token.drop(while: { "('\"`<[{".contains($0) }).first, f == "/" || f == "~" {
                let last = min(i + 12, tokens.count - 1)
                if last == tokens.count - 1, let head = belowTokens.first?.location { // the path may run on below
                    let tail = ns.substring(with: NSRange(location: start, length: NSMaxRange(tokens[last]) - start))
                    let cut = (tail as NSString).length + 1
                    for m in belowTokens.reversed() {
                        let more = belowNS.substring(with: NSRange(location: head, length: NSMaxRange(m) - head))
                        guard let (url, lineRef, rel) = resolve(tail + " " + more), rel.location < cut - 1, NSMaxRange(rel) > cut else { continue }
                        hit = (url, lineRef, NSRange(location: start + rel.location, length: cut - 1 - rel.location),
                               NSRange(location: head, length: NSMaxRange(rel) - cut))
                        used = last
                        break
                    }
                }
                var j = last
                while hit == nil, j > i {
                    if let (url, lineRef, rel) = resolve(ns.substring(with: NSRange(location: start, length: NSMaxRange(tokens[j]) - start))) {
                        hit = (url, lineRef, NSRange(location: start + rel.location, length: rel.length), nil)
                        used = j
                    }
                    j -= 1
                }
            }
            if hit == nil, let (url, lineRef, rel) = resolve(token) {
                hit = (url, lineRef, NSRange(location: start + rel.location, length: rel.length), nil)
            }
            if let hit { out.append(hit) }
            i = used + 1
        }
        return out
    }

    /// "(apple/macOS/Foo.swift:12)" → file URL for apple/macOS/Foo.swift, the
    /// "12" line reference, and the range of just the path part; nil when
    /// nothing on disk matches. Relative paths resolve against the shell's
    /// cwd; existence is the filter that keeps prose like "and/or" from
    /// underlining.
    static func fileLink(token: String, at range: NSRange, cwd: String?) -> (URL, String?, NSRange)? {
        guard token.contains("/") || token.first == "~" else { return nil }
        var core = Substring(token)
        while let f = core.first, "('\"`<[{".contains(f) { core.removeFirst() }
        while let l = core.last, ")'\"`>]},.;:!?".contains(l) { core.removeLast() }
        var lineRef: String?
        if let m = core.range(of: #":\d+(:\d+)?$"#, options: .regularExpression) {
            lineRef = String(core[m].dropFirst()) // compiler-style file.swift:12:5 suffix
            core = core[..<m.lowerBound]
        }
        guard core.count > 1, core.contains("/") || core.first == "~" else { return nil }
        var path = String(core)
        if path.hasPrefix("~") {
            path = (path as NSString).expandingTildeInPath
        } else if !path.hasPrefix("/") {
            guard let cwd else { return nil }
            // relative to the cwd, else to the nearest ancestor that has it — an agent sitting
            // in apple/ that prints apple/macOS/Foo.swift (repo-relative) still gets a link
            var dir = cwd
            while dir.count > 1, !FileManager.default.fileExists(atPath: dir + "/" + path) { dir = (dir as NSString).deletingLastPathComponent }
            path = dir + "/" + path
        }
        path = (path as NSString).standardizingPath
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let lead = token[token.startIndex..<core.startIndex].utf16.count
        return (URL(fileURLWithPath: path), lineRef,
                NSRange(location: range.location + lead, length: core.utf16.count))
    }

    // The shell's cwd (for resolving relative paths) comes from lsof, which is
    // too slow for the scan itself — cache it and refresh off the main thread.
    private var cachedCwd: String?
    private var cwdFetchedAt = Date.distantPast
    private var cwdFetchInFlight = false

    private func refreshCwdIfStale() {
        guard Date().timeIntervalSince(cwdFetchedAt) > 3, !cwdFetchInFlight,
              let pid = process?.shellPid, pid > 0 else { return }
        cwdFetchInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let cwd = TabModel.cwdOf(pid: pid)
            DispatchQueue.main.async {
                guard let self else { return }
                self.cwdFetchInFlight = false
                self.cwdFetchedAt = Date()
                if let cwd { self.cachedCwd = cwd }
            }
        }
    }

    /// URLs → browser. Directories → a Finder window. Files → Quick Look (⌥-click
    /// reveals in Finder), except a file:line reference, which opens VS Code at that line.
    func openLink(_ url: URL, lineRef: String? = nil, reveal: Bool = false) {
        guard url.isFileURL else { NSWorkspace.shared.open(url); return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return }
        if isDir.boolValue {
            NSWorkspace.shared.open(url)
            return
        }
        if let lineRef,
           let esc = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
           let vscode = URL(string: "vscode://file\(esc):\(lineRef)"),
           NSWorkspace.shared.open(vscode) {
            return // falls through to Quick Look if VS Code isn't around
        }
        if reveal { NSWorkspace.shared.activateFileViewerSelecting([url]); return }
        guard window != nil else { NSWorkspace.shared.open(url); return } // chat view: this view is offscreen, no Quick Look
        previewURL = url
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible { panel.reloadData() } else { window?.makeFirstResponder(self); panel.makeKeyAndOrderFront(nil) }
    }

    // Quick Look finds its data source through the responder chain — this view, the first responder.
    private var previewURL: URL?
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { previewURL != nil }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil }

    private func refreshLinkOverlay() {
        wantsLayer = true
        if linkLayer.superlayer !== layer {
            linkLayer.removeFromSuperlayer()
            linkLayer.strokeColor = NSColor(red: 0xB1 / 255.0, green: 0xA5 / 255.0, blue: 0x7E / 255.0, alpha: 0.9).cgColor
            linkLayer.lineWidth = 1
            linkLayer.fillColor = nil
            linkLayer.zPosition = 10
            layer?.addSublayer(linkLayer)
        }
        let path = CGMutablePath()
        let (cellW, cellH) = cellSize()
        for link in screenLinks {
            for span in link.spans {
                let y = frame.height - CGFloat(span.row + 1) * cellH + 1.5
                path.move(to: CGPoint(x: CGFloat(span.cols.lowerBound) * cellW, y: y))
                path.addLine(to: CGPoint(x: CGFloat(span.cols.upperBound) * cellW, y: y))
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        linkLayer.frame = layer?.bounds ?? bounds
        linkLayer.path = screenLinks.isEmpty ? nil : path
        CATransaction.commit()
    }

    private func linkAt(col: Int, row: Int) -> ScreenLink? {
        for link in screenLinks {
            for span in link.spans where span.row == row && span.cols.contains(col) {
                return link
            }
        }
        return nil
    }

    /// Scrolled into history: clicked rows are then viewport rows, which say nothing
    /// about where the cursor (a row of the live screen) is.
    private var scrolledBack: Bool { canScroll && scrollPosition < 1 }

    private func placeCursor(col: Int, row: Int) {
        guard !scrolledBack else { return } // arrow keys from a click in history would walk the shell's history
        let cur = getTerminal().getCursorLocation() // screen-relative, like row/col above
        let dr = row - cur.y
        let dc = col - cur.x
        // only reposition near the cursor (the input area); a click 6+ rows away
        // is output/scrollback and arrow-spamming there would trigger history
        guard abs(dr) <= 5, dr != 0 || dc != 0 else { return }
        var seq = ""
        if dr != 0 { seq += String(repeating: dr < 0 ? "\u{1b}[A" : "\u{1b}[B", count: abs(dr)) }
        if dc != 0 {
            let steps = characters(onRow: row, from: min(col, cur.x), to: max(col, cur.x))
            seq += String(repeating: dc < 0 ? "\u{1b}[D" : "\u{1b}[C", count: min(steps, 400))
        }
        send(txt: seq)
    }

    // Drop files/folders → paste shell-quoted paths
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { return false }
        send(txt: urls.map { shellQuote($0.path) }.joined(separator: " ") + " ")
        window?.makeFirstResponder(self)
        return true
    }
}

extension KnifeTermView: QLPreviewPanelDataSource {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewURL == nil ? 0 : 1 }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { previewURL as NSURL? }
}
