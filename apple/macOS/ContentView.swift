import SwiftUI
import AppKit
import KnifeKit
import UniformTypeIdentifiers

extension Notification.Name {
    static let knifeFocusSearch = Notification.Name("knife.focusSearch")
    static let knifeChatFind = Notification.Name("knife.chatFind") // object: window controller; userInfo["action"]: NSTextFinder.Action
    static let knifeToggleSidebar = Notification.Name("knife.toggleSidebar")
}

@MainActor
func mono(_ size: CGFloat, bold: Bool = false) -> Font {
    let user = AppModel.shared.theme.user
    let allowBold = bold && user.boldText
    if let f = user.chromeFont {
        return NSFont(name: f.regular, size: size) != nil
            ? Font.custom(allowBold ? f.bold : f.regular, size: size)
            : .system(size: size, weight: allowBold ? .medium : .regular)
    }
    return Font.custom(allowBold ? "Space Mono Bold" : "Space Mono", size: size)
}

// Secondary/tertiary labels render grey — vetoed on dark for a no-grey-on-black
// user style, where they become the style's replacement color (or primary).
extension ThemeManager {
    private func hexColor(_ hex: UInt32) -> AnyShapeStyle {
        AnyShapeStyle(Color(red: Double((hex >> 16) & 0xff) / 255,
                            green: Double((hex >> 8) & 0xff) / 255,
                            blue: Double(hex & 0xff) / 255))
    }
    private var greyLift: AnyShapeStyle {
        user.greyReplacementHex.map(hexColor) ?? AnyShapeStyle(.primary)
    }
    var muted: AnyShapeStyle {
        user.greyOnBlack || !isDark ? AnyShapeStyle(.secondary) : greyLift
    }
    var faint: AnyShapeStyle {
        user.greyOnBlack || !isDark ? AnyShapeStyle(.tertiary) : greyLift
    }
    // Shell list: where greys are vetoed, the one loud color belongs to the
    // ACTIVE shell (accent active over plain siblings); the house style keeps
    // bold-primary active over grey inactive.
    var tabActive: AnyShapeStyle {
        guard !user.greyOnBlack, isDark, let hex = user.accentHex else { return AnyShapeStyle(.primary) }
        return hexColor(hex)
    }
    var tabInactive: AnyShapeStyle {
        user.greyOnBlack || !isDark ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)
    }
}

struct ContentView: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject var theme = AppModel.shared.theme
    @AppStorage("sidebarCollapsed") private var collapsed = false
    @AppStorage("sideWidth") private var sideWidth: Double = 220
    @AppStorage("gitPanel") private var gitPanel = false
    @AppStorage("chatView") private var chatView = false
    @AppStorage("boardView") private var boardView = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if !collapsed {
                    SidebarView(controller: controller)
                        .frame(width: max(160, min(480, sideWidth)))
                    Rectangle()
                        .fill(Color.primary.opacity(0.12))
                        .frame(width: 1)
                        .overlay(
                            Rectangle().fill(Color.clear).frame(width: 7)
                                .contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .onChanged { v in sideWidth = max(160, min(480, v.location.x)) })
                                .onHover { inside in inside ? NSCursor.resizeLeftRight.push() : NSCursor.pop() }
                        )
                }
                Group {
                    if boardView {
                        BoardPane(controller: controller)
                    } else if chatView, let tab = controller.activeTab {
                        ChatPane(controller: controller, tab: tab)
                            .id(tab.id) // fresh state per tab: echoes, opened runs, find never carry over
                    } else {
                        TerminalPane(controller: controller)
                            .padding(.leading, 6) // keep TUI list bullets off the separator line
                            .overlay(alignment: .bottomLeading) {
                                if let tab = controller.activeTab, tab.opts.guest != nil { RemoteNote(tab: tab, paper: bg) }
                            }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if gitPanel {
                    Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1)
                    GitPanel(controller: controller).frame(width: 280)
                }
            }
            FooterBar(controller: controller)
        }
        .background(bg)
        .ignoresSafeArea()
    }

    private var bg: Color { Color(nsColor: theme.nsColor(theme.current.background)) }
}

/// Typing into another Mac's session shows here at once; its own screen takes seconds to come back with it.
private struct RemoteNote: View {
    @ObservedObject var tab: TabModel
    let paper: Color
    var body: some View {
        if let n = tab.remoteNote {
            Text(n).font(mono(11)).lineLimit(2).padding(.horizontal, 10).padding(.vertical, 6)
                .background(paper).overlay(Rectangle().stroke(Color.primary.opacity(0.35), lineWidth: 1))
                .padding(8).allowsHitTesting(false)
        }
    }
}

// ─── Terminal host: shows the active tab's NSView ───

struct TerminalPane: NSViewRepresentable {
    @ObservedObject var controller: KnifeWindowController

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        return v
    }

    func updateNSView(_ container: NSView, context: Context) {
        guard let tab = controller.activeTab else {
            container.subviews.forEach { $0.removeFromSuperview() }
            return
        }
        let tv = tab.view
        if tv.superview !== container {
            container.subviews.forEach { $0.removeFromSuperview() }
            tv.frame = container.bounds
            tv.autoresizingMask = [.width, .height]
            container.addSubview(tv)
        }
        DispatchQueue.main.async {
            if let w = tv.window, w.firstResponder !== tv, w.isKeyWindow {
                w.makeFirstResponder(tv)
            }
        }
    }
}

// ─── Sidebar ───

struct SidebarView: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject var theme = AppModel.shared.theme
    @State private var projects: [Project] = []
    @State private var elsewhere: [Project] = []   // in the manifest, checked out only on another Mac
    @State private var query = ""
    @State private var draggingTabId: Int?
    @FocusState private var searchFocused: Bool
    @AppStorage("boardView") private var boardView = false
    @AppStorage("foldedGroups") private var foldedGroups = SessionGroup.dormant.rawValue
    @AppStorage("sideWidth") private var sideWidth: Double = 220
    @State private var held: [Int: SessionGroup]?  // each tab's section when the pointer came onto the list
    @State private var clock = Date()              // moves every 10 s: a session a day idle slides to dormant

    private var q: String { query.trimmingCharacters(in: .whitespaces) }
    /// Open sessions by section (needs you, working, active, dormant), as dragged within each.
    private var sections: [(group: SessionGroup, items: [TabModel])] {
        _ = clock
        return SessionGroup.sections(shownTabs, id: \.id, held: held ?? [:]) { $0.group }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 38) // room for traffic lights

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(sections, id: \.group) { s in
                            let folded = q.isEmpty && SessionGroup.folded(foldedGroups).contains(s.group)
                            Button(action: { foldedGroups = SessionGroup.toggled(s.group, in: foldedGroups) }) {
                                HStack(spacing: 6) {
                                    Text("\(s.group.rawValue) \(s.items.count)").font(mono(9))
                                    Text(folded ? "▸" : "▾").font(mono(9))
                                    Spacer(minLength: 0)
                                }
                                .foregroundStyle(theme.muted)
                                .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            // folded, the session you are in still shows: its row is how you know where you are
                            ForEach(folded ? s.items.filter { $0.id == controller.activeId } : s.items) { tab in tabRow(tab) }
                        }
                    }
                    // rows hold still under the pointer: a session that starts working as you reach for it stays put
                    .onHover { inside in
                        held = inside ? Dictionary(uniqueKeysWithValues: controller.tabs.map { ($0.id, $0.group) }) : nil
                    }
                    Button(action: { controller.addTab() }) {
                        HStack(spacing: 6) {
                            Text("+").font(mono(12))
                            Text("new shell").font(mono(11))
                        }
                        .foregroundStyle(theme.muted)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)

                    // pick the agent for a new tab: one CLI, or several debating until they agree
                    Menu {
                        agentMenuItems(controller.activeTab?.currentCwd ?? controller.activeTab?.opts.cwd ?? NSHomeDirectory())
                    } label: {
                        HStack(spacing: 6) {
                            Text("+").font(mono(12))
                            Text("new agent ▾").font(mono(11))
                        }
                        .foregroundStyle(theme.muted)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()

                    Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1)
                        .padding(.vertical, 6)

                    TextField("⌘K search sessions, projects", text: $query)
                        .textFieldStyle(.plain)
                        .font(mono(11))
                        .focused($searchFocused)
                        .padding(.horizontal, 10).padding(.bottom, 4)
                        .onSubmit { // an open session that matches wins over opening the project again
                            if !q.isEmpty, let tab = sections.first?.items.first {
                                controller.activate(tab.id); boardView = false
                                query = ""; searchFocused = false
                            } else if let first = filtered.first { open(project: first) }
                        }
                        .onExitCommand { query = ""; searchFocused = false }

                    ForEach(filtered) { p in
                        Button(action: { open(project: p) }) {
                            HStack(spacing: 6) {
                                if theme.user.emoticons {
                                    Text(Emoji.forPath(p.path)).font(.system(size: 12))
                                }
                                Text(p.name).font(mono(11)).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(p.path)
                        .contextMenu { projectMenu(p, local: true) }
                    }
                    // manifest projects that only exist on another Mac — open = clone here
                    ForEach(filteredElsewhere) { p in
                        Button(action: { AppModel.shared.openProject(p.path, cmd: "claude"); query = ""; searchFocused = false }) {
                            HStack(spacing: 6) {
                                if theme.user.emoticons {
                                    Text(Emoji.forPath(p.path)).font(.system(size: 12))
                                }
                                Text(p.name).font(mono(11)).lineLimit(1)
                                Spacer(minLength: 0)
                                Text("clone").font(mono(9))
                            }
                            .foregroundStyle(theme.muted)
                            .padding(.horizontal, 10).padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("on another Mac — opens by cloning it here")
                        .contextMenu { projectMenu(p, local: false) }
                    }

                    JobBox()
                }
                .padding(.vertical, 4)
            }

        }
        .onDrop(of: [.text], isTargeted: nil) { _ in draggingTabId = nil; return true }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { n in
            guard (n.object as? NSWindow) === controller.window else { return }
            reload()
        }
        .onReceive(Timer.publish(every: 10, on: .main, in: .common).autoconnect()) { _ in
            reload() // manifest syncs every ~10s
            clock = Date()
            // a row closed under the pointer sends no hover-out: let go once the pointer is really off the sidebar
            if held != nil, let f = controller.window?.frame,
               !NSRect(x: f.minX, y: f.minY, width: max(160, min(480, sideWidth)), height: f.height).contains(NSEvent.mouseLocation) { held = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .knifeFocusSearch)) { _ in
            if controller.window?.isKeyWindow ?? false { searchFocused = true }
        }
    }

    @ViewBuilder
    private func tabRow(_ tab: TabModel) -> some View {
        TabRow(tab: tab, active: tab.id == controller.activeId,
               activate: { controller.activate(tab.id); boardView = false; query = ""; searchFocused = false }, // picking a session leaves the board and the search
               close: { controller.closeTab(tab.id) })
            .opacity(draggingTabId == tab.id ? 0.4 : 1.0)
            .onDrag {
                draggingTabId = tab.id
                return NSItemProvider(object: String(tab.id) as NSString)
            }
            .onDrop(of: [.text], delegate: TabReorderDrop(
                targetId: tab.id, dragging: $draggingTabId, controller: controller))
            .contextMenu {
                if let dir = tab.currentCwd ?? tab.opts.cwd { agentMenu(dir) }
                if let f = tab.fork { Button("Fork Session to a New Tab") { controller.addTab(f) } }
                if tab.opts.guest == nil {
                    Button("Invite to Session…") { Collab.shared.invite(tab) }
                } else {
                    Button(tab.opts.machine.map { "Close on \($0)" } ?? "Leave Session") { controller.closeTab(tab.id) }
                }
            }
    }

    /// Right-click a project: its folder in Finder, its repo's web page (from the git remote;
    /// for another Mac's project, the manifest's).
    @ViewBuilder
    private func projectMenu(_ p: Project, local: Bool) -> some View {
        if local { agentMenu(p.path) }
        if local, FileManager.default.fileExists(atPath: p.path + "/.git") {
            // its own branch and folder (claude --worktree): a second agent in the repo that can't collide with the first
            Button("Open Claude in a Worktree") { AppModel.shared.dispatchOpen(p.path, cmd: "claude --worktree") }
        }
        if local {
            Button("Open Folder in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: p.path)) }
        }
        let remote = local ? Manifest.remote(of: p.path) : Manifest.merged.first { $0.path == p.path }?.remote
        if let url = remote.flatMap(ProjectRef.webURL(forRemote:)) {
            Button("Open Repo Page (\(url.host ?? "web"))") { NSWorkspace.shared.open(url) }
        } else {
            Button("No Git Remote") {}.disabled(true)
        }
        if let remote {
            let tag = Manifest.tags[remote]
            Menu("Run Jobs On" + (tag.map { " (\($0))" } ?? "")) {
                Button("auto — the executor") { Manifest.setRunOn(remote: remote, tag: nil) }
                ForEach(Manifest.machines, id: \.self) { m in Button(m) { Manifest.setRunOn(remote: remote, tag: m) } }
                Button("cloud — the Claude app, not Knife") { Manifest.setRunOn(remote: remote, tag: "cloud") }
            }
        }
    }

    /// New tab in `dir` with one agent, or several debating until they agree.
    @ViewBuilder
    private func agentMenu(_ dir: String) -> some View {
        Menu("Open Agent Here") { agentMenuItems(dir) }
    }

    @ViewBuilder
    private func agentMenuItems(_ dir: String) -> some View {
        ForEach(Agent.allCases, id: \.self) { a in
            Button(a.label) { AppModel.shared.openAgents([a], in: dir) }
        }
        Divider()
        ForEach(TeamMode.allCases, id: \.self) { m in
            Menu(m.label) {
                Button("Claude + Codex + Gemini") { AppModel.shared.openAgents([.claude, .codex, .gemini], in: dir, mode: m) }
                Button("All Four") { AppModel.shared.openAgents(Agent.allCases, in: dir, mode: m) }
                Button("Choose Agents…") { AppModel.shared.chooseAgentsAndOpen(in: dir, mode: m) }
            }
        }
        Divider()
        Button("Sign-in & Plans…") { AgentAccountsWindow.shared.show() }
    }

    private func reload() {
        let (local, remote) = Manifest.sidebarProjects()
        projects = local; elsewhere = remote
    }

    /// The search box narrows the open sessions too: by title or folder name.
    private var shownTabs: [TabModel] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return controller.tabs }
        return controller.tabs.filter {
            $0.title.lowercased().contains(q) || (($0.opts.cwd ?? "") as NSString).lastPathComponent.lowercased().contains(q)
        }
    }

    private var filtered: [Project] { filter(projects) }
    private var filteredElsewhere: [Project] { filter(elsewhere) }

    private func filter(_ list: [Project]) -> [Project] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return list }
        return list.filter { $0.name.lowercased().contains(q) || $0.path.lowercased().contains(q) }
    }

    private func open(project p: Project) {
        Projects.touch(p.path)
        controller.addTab(TabOptions(cwd: p.path, cmd: "claude", title: p.name, restoreCmd: "claude -c"))
        query = ""
        searchFocused = false
        reload()
    }

}

/// Job request box: routed to a project and run in a job tab (same path as the phone).
struct JobBox: View {
    @State private var request = ""

    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1).padding(.vertical, 6)
        TextField("ask — routed to a project, run in a job tab", text: $request, axis: .vertical)
            .textFieldStyle(.plain).font(mono(11)).lineLimit(1...4)
            .padding(.horizontal, 10).padding(.bottom, 4)
            .onSubmit {
                let t = request.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { AppModel.shared.dispatchJob(t) }
                request = ""
            }
    }
}

/// Live-reorders sidebar tabs: dragging a row over another swaps them as you go.
private struct TabReorderDrop: DropDelegate {
    let targetId: Int
    @Binding var dragging: Int?
    let controller: KnifeWindowController

    func dropEntered(info: DropInfo) {
        guard let from = dragging, from != targetId else { return }
        DispatchQueue.main.async { controller.moveTab(from, before: targetId) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        DispatchQueue.main.async { dragging = nil }
        return true
    }
}

// ─── Footer: spans the full window width, below sidebar + terminal ───
// Bordered square buttons in groups — view · panels · find · context · setup; a toggle that's
// on draws inverted. Tooltips carry the keyboard shortcut.

struct FooterBar: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject var theme = AppModel.shared.theme
    @AppStorage("sidebarCollapsed") private var sidebarCollapsed = false
    @AppStorage("gitPanel") private var gitPanel = false
    @AppStorage("chatView") private var chatView = false
    @AppStorage("boardView") private var boardView = false
    @AppStorage("chatZen") private var chatZen = false
    @AppStorage("resumeAtReset") private var resumeAtReset = true // TabModel.resumeAtReset reads the same key
    @State private var hooksOn = HooksInstaller.installed()
    @State private var executor = AppModel.shared.executor
    @State private var ctxScope: String? = nil
    @AppStorage("questionTimeout") private var questionTimeout: Double = 300 // TabModel.questionTimeout reads the same key
    private static let timeouts: [(String, Double)] = [("off", 0), ("1 min", 60), ("2 min", 120), ("5 min", 300), ("10 min", 600), ("30 min", 1800)]

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1)
            HStack(spacing: 8) {
                // The window may be narrower than this row (it can go down to half the screen):
                // the buttons scroll sideways and the agent, model and version stay put.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                    HStack(spacing: -1) { // segmented: shared borders
                        btn("terminal", on: !chatView && !boardView, help: "terminal view  ⌘⌥C") { chatView = false; boardView = false }
                        btn("chat", on: chatView && !boardView, help: "chat view  ⌘⌥C") { chatView = true; boardView = false }
                            btn("board", on: boardView, help: "board: tasks per project, decisions waiting on you, progress  ⌘⌥K") { boardView.toggle() }
                    }
                    if chatView && !boardView {
                        btn("zen", on: chatZen, help: "zen: chat shows only your prompts, questions and each turn's final reply") { chatZen.toggle() }
                    }
                    sep
                    btn("sidebar", on: !sidebarCollapsed, help: "sidebar  ⌘B") { sidebarCollapsed.toggle() }
                    btn("git", on: gitPanel, help: "git panel  ⌘⌥B") { gitPanel.toggle() }
                    sep
                    btn("find", help: "find in this tab  ⌘F · next ⌘G") {
                        let item = NSMenuItem()
                        item.tag = NSTextFinder.Action.showFindInterface.rawValue
                        (NSApp.delegate as? AppDelegate)?.find(item)
                    }
                    sep
                    btn("global ctx", on: ctxScope == "global", help: "context shared by every session") {
                        ctxScope = ctxScope == "global" ? nil : "global"
                    }
                    .popover(isPresented: Binding(get: { ctxScope == "global" }, set: { if !$0 { ctxScope = nil } })) {
                        ContextPanel(scope: "global", cwd: nil)
                    }
                    btn("tab ctx", on: ctxScope == "session", help: "context for this tab's session") {
                        ctxScope = ctxScope == "session" ? nil : "session"
                    }
                    .popover(isPresented: Binding(get: { ctxScope == "session" }, set: { if !$0 { ctxScope = nil } })) {
                        ContextPanel(scope: "session", cwd: controller.activeTab?.currentCwd)
                    }
                    sep
                    btn("theme: " + theme.mode.rawValue, help: "cycle auto · light · dark") { theme.cycle() }
                    btn("style: " + theme.user.id, help: "style profile — house: CW&T; plain: no emoticons, no bold, no grey-on-black, 12pt; ghostty: Ghostty colors, JetBrains Mono, Helvetica Now") { theme.cycleUser() }
                    btn(hooksOn ? "alerts on" : "alerts off", on: hooksOn, help: "Claude Code hooks for working/attention alerts") {
                        _ = HooksInstaller.install(); hooksOn = HooksInstaller.installed()
                    }
                    btn("set default", help: "make Knife the default terminal") { DefaultTerminal.register() }
                    btn(executor ? "jobs: here" : "jobs: off", on: executor, help: "this Mac runs the phone's requests (jobs, project taps) — off when another Mac is the executor") {
                        AppModel.shared.executor.toggle(); executor = AppModel.shared.executor
                    }
                    sep
                    autoPickMenu
                    resumeButton
                    }
                    .padding(1) // room for the button borders, which a scroll view would clip
                }
                if let tab = controller.activeTab, tab.opts.guest == nil { // which agent(s) the tab runs, then its model
                    AgentPicker(tab: tab, paper: Color(nsColor: theme.nsColor(theme.current.background))).id(tab.id)
                }
                if let tab = controller.activeTab {
                    ModelFoot(tab: tab, paper: Color(nsColor: theme.nsColor(theme.current.background)))
                }
                Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
                    .font(mono(9)).foregroundStyle(theme.faint).fixedSize()
            }
            .padding(.leading, 9).padding(.trailing, 10).padding(.vertical, 4)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { n in
            guard (n.object as? NSWindow) === controller.window else { return }
            hooksOn = HooksInstaller.installed()
        }
    }

    private var sep: some View { Rectangle().fill(Color.primary.opacity(0.15)).frame(width: 1, height: 14) }

    /// How long an agent's multiple-choice question waits before Knife picks its first option
    /// (TabModel.autoAnswer); while one is pending in this tab the label counts down to it.
    private var autoPickMenu: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in autoPickLabel(now: ctx.date) }
    }

    /// Resume at reset (TabModel.armResume): on/off, and while this tab waits out a usage limit, when it goes on.
    private var resumeButton: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            let at = controller.activeTab?.resumeAt
            let when = at.map { $0.formatted(Calendar.current.isDateInToday($0) ? .dateTime.hour().minute() : .dateTime.weekday().hour().minute()) }
            btn(when.map { "resumes " + $0 } ?? (resumeAtReset ? "limit: resume" : "limit: wait"), on: resumeAtReset,
                help: "a tab stopped on the usage limit continues by itself when the limit resets") { resumeAtReset.toggle() }
        }
    }

    private func autoPickLabel(now: Date) -> some View {
        let name = Self.timeouts.first { $0.1 == questionTimeout }?.0 ?? "\(Int(questionTimeout))s"
        let left: Int? = controller.activeTab?.askDeadline.map { max(0, Int($0.timeIntervalSince(now).rounded(.up))) }
        let label = left.map { String(format: "auto-pick %d:%02d", $0 / 60, $0 % 60) } ?? ("auto-pick: " + name)
        return Menu {
            ForEach(Self.timeouts, id: \.1) { t in
                Button((t.1 == questionTimeout ? "✓ " : "   ") + t.0) { questionTimeout = t.1 }
            }
        } label: {
            Text(label)
        }
        .menuStyle(.button).menuIndicator(.hidden).fixedSize()
        .buttonStyle(FootButtonStyle(on: left != nil, paper: Color(nsColor: theme.nsColor(theme.current.background))))
        .help("a question left alone this long takes its first (recommended) option")
    }

    private func btn(_ label: String, on: Bool = false, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(label) }
            .buttonStyle(FootButtonStyle(on: on, paper: Color(nsColor: theme.nsColor(theme.current.background))))
            .help(help)
    }
}

/// The active tab's model · effort as a dropdown — per session, since each tab has its own.
/// Empty in a tab with no agent. It also keeps `tab.agent` current, which the Session menu's
/// shortcuts read.
private struct ModelFoot: View {
    @ObservedObject var tab: TabModel
    let paper: Color

    var body: some View {
        HStack(spacing: 0) { // always there, so the task runs before there is anything to show
            if let a = tab.agent {
                Menu { ModelChoices(tab: tab, label: a.label ?? "", codex: a.codex) } label: {
                    Text((a.label ?? "model") + " ▾")
                }
                .menuStyle(.button).menuIndicator(.hidden).fixedSize()
                .buttonStyle(FootButtonStyle(paper: paper))
                .help("this session's model · effort  ⌃⌘1–4 model · ⌥⌘1–5 effort, ⌥⌘0 auto")
            }
        }
        .task(id: tab.id) {
            while !Task.isCancelled {
                var chat: (msgs: [ChatMessage], codex: Bool)?
                if let g = tab.opts.guest {
                    let msgs = Collab.shared.chat(g)
                    if !msgs.isEmpty { chat = (msgs, false) }
                } else {
                    let src = TranscriptReader.source(for: tab, cwd: tab.currentCwd)
                    chat = await Task.detached { TranscriptReader.chat(src) }.value
                }
                guard !Task.isCancelled else { return }
                let now = chat.map { (label: $0.msgs.last { $0.model != nil }?.model, codex: $0.codex) }
                if tab.agent?.label != now?.label || tab.agent?.codex != now?.codex { tab.agent = now }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

/// Square, 1px-bordered, Space Mono; hover tints, press darkens, `on` inverts (ink fill, paper text).
/// `wrap` lets a long label (the chat's question options) wrap instead of staying one line.
struct FootButtonStyle: ButtonStyle {
    var on = false
    let paper: Color
    var wrap = false

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, on: on, paper: paper, wrap: wrap) }

    private struct Face: View {
        let configuration: Configuration
        let on: Bool
        let paper: Color
        let wrap: Bool
        @State private var hover = false

        var body: some View {
            configuration.label
                .font(mono(10)).lineLimit(wrap ? nil : 1).fixedSize(horizontal: !wrap, vertical: true)
                .foregroundStyle(on ? paper : Color.primary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(on ? Color.primary.opacity(configuration.isPressed ? 0.7 : 0.9)
                               : Color.primary.opacity(configuration.isPressed ? 0.16 : hover ? 0.07 : 0))
                .overlay(Rectangle().stroke(Color.primary.opacity(on ? 0.9 : 0.35), lineWidth: 1))
                .contentShape(Rectangle())
                .onHover { hover = $0 }
        }
    }
}

struct TabRow: View {
    @ObservedObject var tab: TabModel
    @ObservedObject var theme = AppModel.shared.theme
    let active: Bool
    let activate: () -> Void
    let close: () -> Void
    @State private var hovering = false

    private let accent = Color(red: 0xB1 / 255.0, green: 0xA5 / 255.0, blue: 0x7E / 255.0)
    private let signalOrange = Color(red: 0xE3 / 255.0, green: 0x5A / 255.0, blue: 0x1E / 255.0)

    var body: some View {
        HStack(spacing: 6) {
            PulseDot(color: tab.attention ? signalOrange : (tab.working ? accent : .clear), size: 6, pulsing: isPulsing)
            if theme.user.emoticons {
                Text(tab.emoji).font(.system(size: 12))
            }
            Text(tab.title).font(mono(11, bold: active)).lineLimit(1)
                .foregroundStyle(active ? theme.tabActive : theme.tabInactive)
            Spacer(minLength: 0)
            TimelineView(.periodic(from: .now, by: tab.working ? 1 : 30)) { _ in
                if let s = tab.statusText { Text(s).font(mono(9)).foregroundStyle(theme.muted).fixedSize() }
            }
            if tab.opts.guest != nil { Text(tab.opts.machine ?? "shared").font(mono(9)).foregroundStyle(.secondary) }
            if hovering {
                Button(action: close) {
                    Text("×").font(mono(11)).foregroundStyle(theme.muted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(active ? Color.primary.opacity(0.16) : Color.clear)
        .overlay(alignment: .leading) {
            if active { Rectangle().fill(accent).frame(width: 3) }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: activate)
        .onHover { hovering = $0 }
    }

    private var isPulsing: Bool { tab.working && !tab.attention }
}

struct ContextPanel: View {
    let scope: String
    let cwd: String?
    @ObservedObject var theme = AppModel.shared.theme

    var body: some View {
        let home = NSHomeDirectory()
        let result = scope == "global" ? (cwd: nil as String?, files: ContextFiles.global()) : ContextFiles.session(cwd: cwd)
        let short = { (p: String) -> String in p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p }
        return VStack(alignment: .leading, spacing: 6) {
            Text(scope == "global" ? "loaded into every session"
                 : "loaded by this tab" + (result.cwd.map { " — " + short($0) } ?? ""))
                .font(mono(10, bold: true))
            if result.files.isEmpty {
                Text(scope == "global" ? "no global context files"
                     : (cwd != nil ? "no project context files" : "no shell running in this tab"))
                    .font(mono(10)).foregroundStyle(theme.muted)
            }
            ForEach(result.files) { f in
                Button(action: { NSWorkspace.shared.open(URL(fileURLWithPath: f.path)) }) {
                    HStack(spacing: 8) {
                        Text((f.path as NSString).lastPathComponent).font(mono(10, bold: true))
                        Text(short((f.path as NSString).deletingLastPathComponent)).font(mono(9)).foregroundStyle(theme.muted).lineLimit(1)
                        Spacer()
                        Text(f.size < 1024 ? "\(f.size)b" : String(format: "%.1fk", Double(f.size) / 1024))
                            .font(mono(9)).foregroundStyle(theme.faint)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .frame(minWidth: 300, alignment: .leading)
    }
}

/// In the footer: which agent(s) this tab runs. Click an agent to add it, click again to
/// drop it; one agent is its own CLI, two or more debate, none is a plain shell.
struct AgentPicker: View {
    @ObservedObject var tab: TabModel
    let paper: Color

    private var summary: String {
        tab.agents.isEmpty ? "shell" : tab.agents.map(\.rawValue).joined(separator: " + ") + (tab.agents.count > 1 ? " · " + tab.mode.rawValue : "")
    }

    var body: some View {
        Menu {
            ForEach(Agent.allCases, id: \.self) { a in
                Button(action: { AppModel.shared.toggleAgent(a, in: tab) }) {
                    if tab.agents.contains(a) { Label(a.label, systemImage: "checkmark") } else { Text(a.label) }
                }
            }
            Divider()
            ForEach(TeamMode.allCases, id: \.self) { m in
                Button(action: { AppModel.shared.setMode(m, in: tab) }) {
                    if tab.mode == m { Label("\(m.label) — \(m.blurb)", systemImage: "checkmark") } else { Text("\(m.label) — \(m.blurb)") }
                }
            }
            Divider()
            Button("Sign-in & Plans…") { AgentAccountsWindow.shared.show() }
        } label: {
            Text(summary + " ▾")
        }
        .menuStyle(.button).menuIndicator(.hidden).fixedSize()
        .buttonStyle(FootButtonStyle(paper: paper))
        .help("the agent(s) this tab runs — one is its own CLI, two or more work as a team")
    }
}
