import AppKit
import SwiftUI
import KnifeKit

@MainActor
final class KnifeWindowController: NSWindowController, NSWindowDelegate, ObservableObject {
    @Published var tabs: [TabModel] = []
    @Published var activeId: Int?
    var chatPanes = 0 // ChatPanes up (not their terminal fallback): a count, since tab switches overlap appear/disappear
    var chatShowing: Bool { chatPanes > 0 } // ⌘F/⌘G go to the chat's find bar
    /// The untouched shell a fresh window opens with; replaced by the first real tab.
    var defaultTabId: Int?

    var activeTab: TabModel? { tabs.first { $0.id == activeId } }
    /// The sidebar's order: by section, then as dragged. ⌘1–9, ⌘⇧[ ] and the tab ⌘W lands on follow it.
    var displayTabs: [TabModel] { SessionGroup.sections(tabs, id: \.id) { $0.group }.flatMap(\.items) }
    /// A tab changed section (started working, needs you, …): the sidebar redraws.
    func regroup() { objectWillChange.send() }

    convenience init(bounds: NSRect?) {
        let minWidth = (NSScreen.main?.visibleFrame.width ?? 800) / 2 // half the screen: a window tiled to one side still fits
        var rect = bounds ?? NSRect(x: 0, y: 0, width: 1100, height: 700)
        rect.size.width = max(rect.width, minWidth) // a narrower window saved by an older version
        let win = NSWindow(contentRect: rect,
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.tabbingMode = .disallowed
        win.minSize = NSSize(width: minWidth, height: 240)
        win.isReleasedWhenClosed = false
        self.init(window: win)
        win.delegate = self
        win.backgroundColor = AppModel.shared.theme.nsColor(AppModel.shared.theme.current.background)
        win.contentView = NSHostingView(rootView: ContentView(controller: self))
        if bounds != nil { win.setFrame(rect, display: true) } else { win.center() }
        if let v = win.screen?.visibleFrame, win.frame.maxX > v.maxX { // widened past the edge: slide back in
            win.setFrameOrigin(NSPoint(x: max(v.minX, v.maxX - win.frame.width), y: win.frame.minY))
        }
    }

    @discardableResult
    func addTab(_ opts: TabOptions = TabOptions(), activateIt: Bool = true) -> TabModel {
        let tab = TabModel(id: AppModel.shared.takeTabId(), opts: opts)
        tabs.append(tab)
        AppModel.shared.tabOpened(tab, in: self)
        if activateIt { activate(tab.id) }
        return tab
    }

    func activate(_ id: Int) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        activeId = id
        if let cwd = activeTab?.opts.cwd { Projects.touch(cwd) } // switching to a tab = using its project
        if NSApp.isActive, window?.isKeyWindow ?? false, let t = activeTab, t.attention {
            t.seen()
        }
        AppModel.shared.saveSessionSoon()
    }

    func closeTab(_ id: Int, keepAlive: Bool = false) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let shown = displayTabs, at = shown.firstIndex { $0.id == id } ?? 0
        let tab = tabs.remove(at: idx)
        if !keepAlive {
            tab.terminate()
            AppModel.shared.tabClosed(tab)
        }
        if tabs.isEmpty {
            if keepAlive || AppModel.shared.windows.count > 1 {
                window?.close()
            } else {
                addTab()
                defaultTabId = activeId
            }
            return
        }
        if activeId == id { let rest = shown.filter { $0.id != id }; activate(rest[min(at, rest.count - 1)].id) }
        AppModel.shared.saveSessionSoon()
    }

    func moveTab(_ id: Int, before targetId: Int) {
        guard id != targetId,
              let from = tabs.firstIndex(where: { $0.id == id }),
              let to = tabs.firstIndex(where: { $0.id == targetId }) else { return }
        tabs.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        AppModel.shared.saveSessionSoon()
    }

    func cycle(_ dir: Int) {
        let tabs = displayTabs
        guard let cur = activeId, let i = tabs.firstIndex(where: { $0.id == cur }), !tabs.isEmpty else { return }
        activate(tabs[(i + dir + tabs.count) % tabs.count].id)
    }

    func windowWillClose(_ notification: Notification) {
        AppModel.shared.windowClosing(self)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let t = activeTab, t.attention { t.seen() }
        AppModel.shared.mostRecentWindow = self
    }

    func windowDidMove(_ notification: Notification) { AppModel.shared.saveSessionSoon() }
    func windowDidResize(_ notification: Notification) { AppModel.shared.saveSessionSoon() }
}
