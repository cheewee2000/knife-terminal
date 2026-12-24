import AppKit
import KnifeKit

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let theme = ThemeManager()
    var windows: [KnifeWindowController] = []
    weak var mostRecentWindow: KnifeWindowController?
    private var nextTabId = Manifest.tabIdBase
    private var owner: [Int: KnifeWindowController] = [:] // tab id → window
    private var tabById: [Int: TabModel] = [:]
    var sync: SyncPublisher?
    private var socket: UnixSocketServer?
    private var napBlocker: NSObjectProtocol?
    private var saveTimer: Timer?
    private var debounceTimer: Timer?

    func takeTabId() -> Int { defer { nextTabId += 1 }; return nextTabId }

    func tab(_ id: Int) -> TabModel? { tabById[id] }
    func window(of tab: TabModel) -> KnifeWindowController? { owner[tab.id] }

    /// The window to talk to: key, else most recently used, else any.
    func frontWindow() -> KnifeWindowController? {
        if let k = NSApp.keyWindow, let wc = windows.first(where: { $0.window == k }) { return wc }
        if let m = mostRecentWindow, windows.contains(where: { $0 === m }) { return m }
        return windows.last
    }

    // ─── Lifecycle ───

    func start() {
        socket = UnixSocketServer(path: (NSHomeDirectory() as NSString).appendingPathComponent(".knife-terminal.sock")) { [weak self] msg in
            DispatchQueue.main.sync { self?.handleSocketMessage(msg) }   // sync: the reply goes back on the same connection
        }
        socket?.start()
        // App Nap suspends the process when every window is occluded, so socket
        // "open" pings from the Finder quick action would sit unhandled until focus.
        napBlocker = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .automaticTerminationDisabled, .suddenTerminationDisabled],
            reason: "terminal sessions + socket server")
        HooksInstaller.upgrade()
        restoreSession()
        saveTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            Task { @MainActor in
                AppModel.shared.saveSession()
                AppModel.shared.checkSocket()
            }
        }
        if Self.hasCloudKitEntitlement {
            let publisher = SyncPublisher()
            sync = publisher
            publisher.start()
        }
    }

    /// After joining or leaving another Mac's zone: a fresh publisher against the new zone.
    func restartSync() {
        sync?.stop()
        Collab.shared.dropMirrors() // they belong to the zone we are leaving
        let publisher = SyncPublisher()
        sync = publisher
        publisher.start()
    }

    /// CKContainer(identifier:) kills the process when the binary isn't signed
    /// with the iCloud entitlement (e.g. unsigned local builds) — check first.
    private static var hasCloudKitEntitlement: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) != nil
    }

    func checkSocket() { socket?.rebindIfNeeded() }

    func shutdown() {
        saveSession()
        socket?.stop()
        for wc in windows { for t in wc.tabs { t.terminate() } }
    }

    func tabOpened(_ tab: TabModel, in wc: KnifeWindowController) {
        owner[tab.id] = wc
        tabById[tab.id] = tab
        saveSessionSoon()
        sync?.tabOpened(tab)
    }

    /// `byUser`: this tab was closed on purpose, not swept up by its window closing or a quit.
    func tabClosed(_ tab: TabModel, byUser: Bool = true) {
        owner.removeValue(forKey: tab.id)
        tabById.removeValue(forKey: tab.id)
        agents.removeValue(forKey: tab.id)
        mainDone.remove(tab.id)
        pendingStop[tab.id]?.cancel(); pendingStop.removeValue(forKey: tab.id)
        saveSessionSoon()
        sync?.tabClosed(tab.id)
        Collab.shared.tabClosed(tab, byUser: byUser)
    }

    func processExited(tabId: Int) {
        guard let wc = owner[tabId] else { return }
        wc.closeTab(tabId)
    }

    func windowClosing(_ wc: KnifeWindowController) {
        saveSession() // capture before the tabs die
        for t in wc.tabs { t.terminate(); tabClosed(t, byUser: false) }
        wc.tabs.removeAll()
        windows.removeAll { $0 === wc }
        // a mini terminal still open keeps the app (and whatever it is running) alive; the app
        // then quits when the last window closes (applicationShouldTerminateAfterLastWindowClosed)
        if windows.isEmpty && minis.isEmpty { NSApp.terminate(nil) }
    }

    @discardableResult
    func newWindow(bounds: NSRect? = nil, withTab: Bool = true) -> KnifeWindowController {
        let wc = KnifeWindowController(bounds: bounds)
        windows.append(wc)
        wc.showWindow(nil)
        if withTab {
            wc.addTab()
            wc.defaultTabId = wc.activeId
        }
        return wc
    }

    // ─── Mini popout terminals (⌘N): plain shells, not saved or mirrored ───

    var minis: [MiniTermController] = []

    func newMiniTerm() {
        minis.append(MiniTermController())
    }

    func miniClosed(_ m: MiniTermController) {
        minis.removeAll { $0 === m }
    }

    // ─── Open requests (files, urls, socket "open <dir>") ───

    struct OpenRequest { var cwd: String?; var cmd: String?; var title: String? }

    func openRequest(for target: String) -> OpenRequest? {
        if target.hasPrefix("ssh://") || target.hasPrefix("telnet://") {
            guard let u = URL(string: target), let host = u.host else { return nil }
            let user = u.user.map { $0 + "@" } ?? ""
            let scheme = u.scheme ?? "ssh"
            var port = ""
            if let p = u.port { port = scheme == "ssh" ? " -p \(p)" : " \(p)" }
            return OpenRequest(cwd: nil, cmd: "\(scheme) \(user)\(host)\(port)", title: host)
        }
        if target.hasPrefix("x-man-page://") {
            let page = target.replacingOccurrences(of: "x-man-page://", with: "")
            return OpenRequest(cwd: nil, cmd: "man " + page, title: "man " + page)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target, isDirectory: &isDir) else { return nil }
        if isDir.boolValue {
            return OpenRequest(cwd: target, cmd: nil, title: (target as NSString).lastPathComponent)
        }
        return OpenRequest(cwd: (target as NSString).deletingLastPathComponent,
                           cmd: shellQuote(target), title: (target as NSString).lastPathComponent)
    }

    func dispatchOpen(_ target: String, cmd: String? = nil) {
        guard var req = openRequest(for: target) else { return }
        if let cmd { req.cmd = cmd }
        if let cwd = req.cwd { Projects.touch(cwd) }
        let wc = frontWindow() ?? newWindow(withTab: false)
        wc.addTab(TabOptions(cwd: req.cwd, cmd: req.cmd, title: req.title,
                             restoreCmd: ["claude": "claude -c", "codex": "codex resume --last"][req.cmd ?? ""]))
    }

    // ─── Jobs: the executor runs each request in its own tab (knife-job.sh) ───

    private var jobScript: String { Bundle.main.path(forResource: Manifest.scriptName, ofType: "sh") ?? "" }

    /// Whether this Mac takes the phone's requests (jobs, project taps). Off on a
    /// Mac that only mirrors its own tabs while another one is the executor.
    var executor: Bool {
        get { UserDefaults.standard.object(forKey: "knife.executor") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "knife.executor") }
    }

    /// `here`: forwarded from the executor after routing — run it, don't route elsewhere again.
    func dispatchJob(_ text: String, here: Bool = false) {
        let wc = frontWindow() ?? newWindow(withTab: false)
        wc.addTab(TabOptions(cwd: Manifest.dir + "/jobs",
                             cmd: "\(here ? "KNIFE_HERE=1 " : "")bash \(shellQuote(jobScript)) run \(shellQuote(text))",
                             title: "job: " + String(text.prefix(40))), activateIt: false)
    }

    /// Open a project by a path from any machine's manifest entry: this
    /// machine's checkout when it has one, else clone it first (a lazy clone
    /// on first use — the manifest carries the remote, not the checkout).
    func openProject(_ path: String, cmd: String) {
        let (local, ref) = Manifest.resolve(path: path)
        if let local { dispatchOpen(local, cmd: cmd); return }
        guard let remote = ref?.remote else { return }
        let dir = Manifest.dir + "/projects", name = Manifest.cloneName(remote)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let wc = frontWindow() ?? newWindow(withTab: false)
        wc.addTab(TabOptions(cwd: dir, cmd: "git clone \(shellQuote(remote)) \(shellQuote(name)) && cd \(shellQuote(name)) && \(cmd)",
                             title: name, restoreCmd: cmd == "claude" ? "claude -c" : "codex resume --last"))
    }

    // ─── Agents: one CLI per tab, or several debating the same task (knife-debate.sh) ───

    private var debateScript: String { Bundle.main.path(forResource: "knife-debate", ofType: "sh") ?? "" }

    /// The tab a set of agents runs in `dir`: one agent is its own interactive CLI; two or more is a prompt loop that
    /// sends every prompt to all of them (they debate it, then the lead applies it); none is a plain shell.
    private func agentOptions(_ agents: [Agent], in dir: String, mode: TeamMode = .auto) -> TabOptions {
        let name = (dir as NSString).lastPathComponent
        if agents.isEmpty { return TabOptions(cwd: dir, title: name) }
        if agents.count == 1, let a = agents.first {
            return TabOptions(cwd: dir, cmd: a.command, title: "\(name) · \(a.rawValue)", restoreCmd: a.restoreCommand)
        }
        let list = agents.map(\.rawValue).joined(separator: ",")
        let env = mode == .auto ? "" : "KNIFE_MODE=\(mode.rawValue) "
        let cmd = "\(env)bash \(shellQuote(debateScript)) \(shellQuote(list))"
        return TabOptions(cwd: dir, cmd: cmd, title: "\(name) · \(list)", restoreCmd: cmd)
    }

    func openAgents(_ agents: [Agent], in dir: String, mode: TeamMode = .auto) {
        guard !agents.isEmpty else { return }
        Projects.touch(dir)
        (frontWindow() ?? newWindow(withTab: false)).addTab(agentOptions(agents, in: dir, mode: mode))
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The tab's agent menu: toggle `agent` in this tab's set. The tab itself is never replaced — the running
    /// agent is stopped and the new one starts in the same terminal, so scrollback and history stay.
    func toggleAgent(_ agent: Agent, in tab: TabModel) {
        var set = tab.agents
        if let i = set.firstIndex(of: agent) { set.remove(at: i) } else { set.append(agent) }
        if tab.working {
            let a = NSAlert(); a.messageText = "This tab is busy"
            a.informativeText = "Changing the agent stops what it is doing. The conversation and everything on screen stay in this tab."
            a.addButton(withTitle: "Change"); a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        restart(tab, with: set)
    }

    /// Debate ⇄ work together for this tab. With two or more agents the loop restarts in place in the new mode;
    /// with fewer it is remembered for when another agent is added.
    func setMode(_ mode: TeamMode, in tab: TabModel) {
        guard tab.mode != mode else { return }
        tab.mode = mode
        if tab.agents.count > 1 { restart(tab, with: tab.agents) }
    }

    private func restart(_ tab: TabModel, with agents: [Agent]) {
        let (cmd, restore) = agentCommand(agents, for: tab)
        tab.switchAgents(to: agents, command: cmd, restore: restore)
    }

    /// What a set of agents runs in an existing tab: one agent resumes its earlier session if this tab had one;
    /// several share the tab's debate history and are pointed at Claude's transcript; none is the plain shell.
    private func agentCommand(_ agents: [Agent], for tab: TabModel) -> (cmd: String?, restore: String?) {
        if agents.isEmpty { return (nil, nil) }
        if agents.count == 1, let a = agents.first {
            if a == .claude, let sid = tab.sessionId, sid.isSessionId {
                return ("claude --resume \(sid)", "claude -c")
            }
            return (tab.used.contains(a) ? a.restoreCommand : a.command, a.restoreCommand)
        }
        // a short command typed into the shell: the environment and long paths live in a launcher file
        let list = agents.map(\.rawValue).joined(separator: ",")
        var body = "#!/bin/bash\nexport KNIFE_MODE=\(tab.mode.rawValue)\nexport KNIFE_DEBATE_DIR=\(shellQuote(Manifest.dir + "/debates/tab-\(tab.id)-\(tab.stamp)"))\n"
        if let t = tab.transcriptPath { body += "export KNIFE_PRIOR=\(shellQuote(t))\n" }
        body += "exec bash \(shellQuote(debateScript)) \(shellQuote(list))\n"
        let dir = Manifest.dir + "/launch", file = dir + "/tab-\(tab.id)-\(tab.stamp).sh"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? body.write(toFile: file, atomically: true, encoding: .utf8)
        let cmd = "bash \(shellQuote(file))"
        return (cmd, cmd)
    }

    /// "Choose Agents…": tick the agents (two or more) and pick debate or work together.
    func chooseAgentsAndOpen(in dir: String, mode: TeamMode = .auto) {
        let box = NSStackView(); box.orientation = .vertical; box.alignment = .leading; box.spacing = 4
        let checks = Agent.allCases.map { a -> NSButton in
            let b = NSButton(checkboxWithTitle: a.label, target: nil, action: nil)
            b.state = a == .claude || a == .codex ? .on : .off; box.addArrangedSubview(b); return b
        }
        let pop = NSPopUpButton(frame: .zero, pullsDown: false)
        pop.addItems(withTitles: TeamMode.allCases.map { "\($0.label) — \($0.blurb)" }); pop.selectItem(at: TeamMode.allCases.firstIndex(of: mode) ?? 0)
        box.addArrangedSubview(pop)
        let alert = NSAlert(); alert.messageText = "Agents in \((dir as NSString).lastPathComponent)"
        alert.informativeText = "Pick two or more agents, and how they work."; alert.accessoryView = box
        alert.addButton(withTitle: "Next"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let picked = zip(Agent.allCases, checks).filter { $0.1.state == .on }.map(\.0)
        guard picked.count > 1 else { NSSound.beep(); return }
        openAgents(picked, in: dir, mode: TeamMode.allCases[max(0, pop.indexOfSelectedItem)])
    }

    /// Turn a folder into a project: git init + private GitHub remote, then claude.
    func adoptFolder(_ dir: String) {
        // A tab whose folder is missing starts in the home directory instead, and
        // `adopt .` there would git-init the home directory and push it to GitHub.
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue,
              (dir as NSString).standardizingPath != NSHomeDirectory() else { return }
        Projects.touch(dir)
        let wc = frontWindow() ?? newWindow(withTab: false)
        wc.addTab(TabOptions(cwd: dir, cmd: "bash \(shellQuote(jobScript)) adopt . && claude",
                             title: (dir as NSString).lastPathComponent, restoreCmd: "claude -c"))
        NSApp.activate(ignoringOtherApps: true)
    }

    // ─── Attention: Claude Code hooks ping the socket with the tab id ───

    static let workingEvents: Set<String> = ["UserPromptSubmit", "PreToolUse", "PostToolUse", "SubagentStart", "SubagentStop", "TaskCompleted"]
    private var agents: [Int: Int] = [:]     // tab id → live subagent count
    private var mainDone: Set<Int> = []      // saw Stop; only background agents may still run
    private var pendingStop: [Int: DispatchWorkItem] = [:]
    private let stopQuiet: TimeInterval = 2.0

    @discardableResult
    private func handleSocketMessage(_ msg: String) -> String? {
        let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
        // "tab …" → the job overseer driving visible tabs (knife-tab, see knife-job.sh); these reply
        if trimmed.hasPrefix("tab ") { return handleTabCommand(String(trimmed.dropFirst(4))) }
        // "open <dir>" → new tab in <dir> running claude (Finder "Open with Claude" quick action)
        if trimmed.hasPrefix("open ") {
            let dir = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue {
                dispatchOpen(dir, cmd: "claude")
                NSApp.activate(ignoringOtherApps: true)
                frontWindow()?.window?.makeKeyAndOrderFront(nil)
            }
            return nil
        }
        // "adopt <dir>" → git init + remote + claude tab; "alert <tab> <msg>" → attention + push (job runner)
        // "forward <machine> <text>" → the job runner routed a request to a project that runs on another Mac
        if trimmed.hasPrefix("forward ") {
            let parts = trimmed.dropFirst(8).split(separator: " ", maxSplits: 1)
            if parts.count == 2 { sync?.forward(to: String(parts[0]), path: CloudSync.jobPrefix + String(parts[1])) }
            return nil
        }
        if trimmed.hasPrefix("adopt ") {
            adoptFolder(String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines))
            return nil
        }
        if trimmed.hasPrefix("alert ") {
            let parts = trimmed.dropFirst(6).split(separator: " ", maxSplits: 1)
            guard let id = parts.first.flatMap({ Int($0) }), parts.count == 2 else { return nil }
            if let tab = tabById[id] { tab.working = false; markAttention(tab, fromBell: false) }
            chime()
            sync?.publishAlert(tabTitle: tabById[id]?.title ?? "job", message: String(parts[1]), tabId: id)
            return nil
        }
        guard let sp = trimmed.firstIndex(where: { $0 == " " || $0 == "\n" }) ?? (Int(trimmed) != nil ? trimmed.endIndex : nil),
              let id = Int(trimmed[trimmed.startIndex..<sp]) else { return nil }
        var type = "stop"
        var hook: [String: Any] = [:]
        let rest = sp < trimmed.endIndex ? String(trimmed[trimmed.index(after: sp)...]) : ""
        if let data = rest.data(using: .utf8),
           let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            hook = j
            type = (j["notification_type"] as? String) ?? (j["hook_event_name"] as? String) ?? type
        }
        if let tab = tabById[id] { // this tab's own transcript, so its chat never shows a sibling tab's session
            if type == "SessionEnd" { tab.transcriptPath = nil }
            else if let p = hook["transcript_path"] as? String, !p.isEmpty { tab.transcriptPath = p }
        }
        if type == "SessionStart" { // hooked only to learn the new transcript (/clear, resume) and where the session lives
            if let c = hook["cwd"] as? String, !c.isEmpty { tabById[id]?.sessionCwd = c }
            return nil
        }
        if let tab = tabById[id], tab.agents == [.claude],   // only while claude is what the tab runs
           let sid = hook["session_id"] as? String, sid.isSessionId {
            tab.sessionId = sid
        }
        if let tab = tabById[id] { // a question is up from its PreToolUse until any non-notification event
            if hook["hook_event_name"] as? String == "PreToolUse", hook["tool_name"] as? String == "AskUserQuestion" { tab.askStarted() }
            else if hook["hook_event_name"] as? String != "Notification" { tab.askEnded() }
        }
        attention(id: id, type: type, hook: hook)
        return nil
    }

    /// Overseer primitives — the same things a person does with a tab:
    ///   open <dir> / shell <dir>   new tab in <dir> running claude / a plain shell → its id
    ///   type <id> <text>           text + ⏎ (paste-style, like the phone)
    ///   key <id> <keys…>           enter esc tab shift-tab space backspace up/down/left/right ctrl-<a-z> or a character
    ///   read <id>                  the rendered screen, plain text
    ///   links <id>                 what is underlined as a link: "row col url[:line]" per span
    ///   status <id>                working | attention | idle | gone
    ///   echo <id> <text>           print a line on the tab's screen (the overseer's log, no tty needed)
    private func handleTabCommand(_ cmd: String) -> String {
        let parts = cmd.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        let verb = parts.first ?? ""
        if verb == "open" || verb == "shell" {
            let dir = ((parts.dropFirst().joined(separator: " ")) as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return "error: no such directory" }
            Projects.touch(dir)
            let wc = frontWindow() ?? newWindow(withTab: false)
            let tab = wc.addTab(TabOptions(cwd: dir, cmd: verb == "open" ? "claude" : nil,
                                           title: (dir as NSString).lastPathComponent,
                                           restoreCmd: verb == "open" ? "claude -c" : nil))
            NSApp.activate(ignoringOtherApps: true)
            return String(tab.id)
        }
        guard parts.count >= 2, let id = Int(parts[1]) else { return "error: usage" }
        guard let tab = tabById[id] else { return verb == "status" ? "gone" : "error: no tab \(id)" }
        let arg = parts.count > 2 ? parts[2] : ""
        switch verb {
        case "type":
            tab.working = false; tab.attention = false; tab.limited = false; tabStateChanged(tab)   // like a keypress: stale "waiting" cleared
            tab.view.typeLine(arg)
            return "ok"
        case "key":   // one or more keys, space-separated, ~150 ms apart (menus need the gap)
            let keys = ["enter": "\r", "esc": "\u{1b}", "tab": "\t", "shift-tab": "\u{1b}[Z", "space": " ",
                        "backspace": "\u{7f}", "up": "\u{1b}[A", "down": "\u{1b}[B", "left": "\u{1b}[D", "right": "\u{1b}[C"]
            var seqs: [String] = []
            for k in arg.split(separator: " ").map(String.init) {
                if let s = keys[k] { seqs.append(s) }
                else if k.hasPrefix("ctrl-"), k.count == 6, let a = k.last?.asciiValue, a >= 97, a <= 122 { seqs.append(String(UnicodeScalar(a - 96))) }
                else if k.count == 1 { seqs.append(k) }
                else { return "error: unknown key \(k)" }
            }
            tab.working = false; tab.attention = false; tab.limited = false; tabStateChanged(tab)
            tab.view.press(seqs)
            return "ok"
        case "read": return tab.view.plainScreen()
        case "links": return tab.view.linkSummary()
        case "echo": tab.view.feed(text: "\r\n" + arg); return "ok"
        case "status": return tab.limited ? "limit" : tab.working ? "working" : tab.attention ? "attention" : "idle"
        default: return "error: unknown command"
        }
    }

    /// Ported from the Electron main process: working events animate; a Stop
    /// only chimes when no sub-agents are live, after a short quiet window.
    private func attention(id: Int, type: String, hook: [String: Any] = [:]) {
        let tab = tabById[id]
        tab?.needsYou = type == "permission_prompt" || type == "elicitation_dialog"
        if let tab { window(of: tab)?.regroup() }
        if type == "StopFailure" { tab?.limited = hook["error"] as? String == "rate_limit" }
        else if type != "idle_prompt" { tab?.limited = false }   // the idle nag after it is no new turn
        if Self.workingEvents.contains(type) {
            pendingStop[id]?.cancel(); pendingStop.removeValue(forKey: id)
            switch type {
            case "UserPromptSubmit":
                agents[id] = 0; mainDone.remove(id) // fresh turn: recover from drift
                if let p = hook["prompt"] as? String, !p.isEmpty { tab?.lastPrompt = p }
                tab?.activity = nil
            case "PreToolUse", "PostToolUse":
                mainDone.remove(id) // main loop active again (e.g. re-invoked after a task)
                if type == "PreToolUse", let n = hook["tool_name"] as? String {
                    tab?.activity = ChatTranscript.toolLabel(n, hook["tool_input"] as? [String: Any])
                }
            case "SubagentStart":
                agents[id] = (agents[id] ?? 0) + 1
            case "SubagentStop":
                agents[id] = max(0, (agents[id] ?? 0) - 1)
                if mainDone.contains(id) && (agents[id] ?? 0) == 0 {
                    scheduleStopFinish(id: id) // last background agent done after Stop: now finish
                    return
                }
            case "TaskCompleted":
                if mainDone.contains(id) { return } // don't resurrect the dot after Stop
            default: break
            }
            if let tab, !tab.working { tab.working = true; tabStateChanged(tab) }
            return
        }
        pendingStop[id]?.cancel(); pendingStop.removeValue(forKey: id)
        if type == "Stop" {
            tab?.lastReply = hook["last_assistant_message"] as? String
            mainDone.insert(id)
            if (agents[id] ?? 0) > 0 { return } // background agents still running: finish on last SubagentStop
            scheduleStopFinish(id: id)
            return
        }
        if let tab, tab.working { tab.working = false; tabStateChanged(tab) }
        if type == "SessionEnd" { agents.removeValue(forKey: id); mainDone.remove(id); return }
        if let tab { markAttention(tab, fromBell: false) }
        chime(needsYou: tab?.needsYou == true)
        // StopFailure: an API error ended the turn instead of a Stop (rate_limit, overloaded, …)
        let failure = (hook["error"] as? String).map { $0 == "rate_limit" ? "hit the usage limit" : "stopped on an API error (\($0))" }
        publishAlert(id: id, type: type, detail: type == "StopFailure" ? failure : hook["message"] as? String)
    }

    /// Everything is done (main agent stopped, no live subagents): after the
    /// quiet window, clear the dot, chime, and publish the alert.
    private func scheduleStopFinish(id: Int) {
        pendingStop[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingStop.removeValue(forKey: id)
            if let tab = self.tabById[id] {
                tab.working = false
                self.markAttention(tab, fromBell: false)
                self.tabStateChanged(tab)
                Board.shared.turnEnded(tab)
            }
            self.chime()
            self.publishAlert(id: id, type: "Stop", detail: self.tabById[id]?.lastReply)
        }
        pendingStop[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + stopQuiet, execute: work)
    }

    func markAttention(_ tab: TabModel, fromBell: Bool) {
        let wc = owner[tab.id]
        let isVisibleActive = tab.id == wc?.activeId && (wc?.window?.isKeyWindow ?? false) && NSApp.isActive
            && !UserDefaults.standard.bool(forKey: "boardView") // the board is up instead of the tab
        if fromBell && isVisibleActive { return } // a bell in the tab you're looking at is just a bell
        if !isVisibleActive { tab.attention = true; tabStateChanged(tab) }
    }

    func bellRang(in tab: TabModel) {
        markAttention(tab, fromBell: true)
        // with hooks on, claude rings the bell at the same moments the hooks chime — don't double up
        if !HooksInstaller.installed() { chime() }
    }

    /// Glass when a turn is done, Ping when the agent is waiting on an answer from you.
    func chime(needsYou: Bool = false) {
        NSSound(contentsOfFile: "/System/Library/Sounds/\(needsYou ? "Ping" : "Glass").aiff", byReference: true)?.play()
    }

    /// The push says what the tab wants: the Notification's text ("Claude needs your permission to
    /// use Bash"), else the last paragraph of claude's reply at Stop, cut to 200 characters.
    private func publishAlert(id: Int, type: String, detail: String? = nil) {
        guard let tab = tabById[id] else { return }
        let gist = Self.gist(detail)
        let msg = gist.isEmpty ? (type == "Stop" ? "ready for input" : "needs attention") : gist
        sync?.publishAlert(tabTitle: tab.title, message: "\(tab.title) — \(msg)", tabId: id)
    }

    /// What a reply comes down to: its last paragraph on one line, cut to 200 characters.
    static func gist(_ text: String?) -> String {
        let last = text?.components(separatedBy: "\n\n").last(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        let g = (last ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return g.count > 200 ? String(g.prefix(199)) + "…" : g
    }

    func tabStateChanged(_ tab: TabModel) {
        window(of: tab)?.regroup()
        sync?.tabStateChanged(tab)
    }

    // ─── Session persistence (same shape as the Electron session.json) ───

    struct SavedTab: Codable { var title: String?; var cwd: String?; var cmd: String?; var active: Bool?
        var lastActive: Double? } // epoch seconds: active or dormant survives a relaunch
    struct SavedWindow: Codable { var bounds: Bounds?; var tabs: [SavedTab]
        struct Bounds: Codable { var x: Double; var y: Double; var width: Double; var height: Double } }
    struct SavedSession: Codable { var windows: [SavedWindow] }

    private var lastSaved: SavedSession?

    private var sessionURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Knife Terminal/session.json")
    }
    private var legacySessionURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("knife-terminal/session.json")
    }

    func saveSessionSoon() {
        debounceTimer?.invalidate()
        debounceTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { _ in
            Task { @MainActor in AppModel.shared.saveSession() }
        }
    }

    func saveSession() {
        let saved = windows.compactMap { wc -> SavedWindow? in
            // guest tabs come back through the share, not the session file; a job's own tab has
            // nothing to resume and would return as an empty "job: …" shell on every launch
            let own = wc.tabs.filter { $0.opts.guest == nil && !($0.opts.cwd == Manifest.dir + "/jobs" && $0.opts.restoreCmd == nil) }
            guard !own.isEmpty else { return nil }
            let b = wc.window?.frame ?? .zero
            let tabs = own.map { t in
                // `claude -c` would reopen the folder's latest session — two tabs in one project would both get it
                // A tab whose folder was missing when it opened (volume not mounted, Dropbox not
                // synced yet) is sitting in the home directory: keep the folder it belongs to,
                // or the next save forgets the project for good.
                // Only while the shell is still parked there: a folder renamed or deleted under a
                // running tab has a real cwd worth saving.
                let live = t.currentCwd
                let missing = (live == nil || live == NSHomeDirectory())
                    && (t.opts.cwd.map { !FileManager.default.fileExists(atPath: $0) } ?? false)
                let resume = t.agents == [.claude] ? t.sessionId.map { "claude --resume \($0)" } : nil // claude's own session only while claude is what the tab runs
                // a session resumes only from the folder it started in — under `claude --worktree` that is the worktree, not the shell's folder
                let home = resume == nil ? nil : t.sessionCwd.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
                return SavedTab(title: t.title, cwd: missing ? t.opts.cwd : home ?? live, cmd: resume ?? t.opts.restoreCmd,
                         active: t.id == wc.activeId, lastActive: t.lastActivity?.timeIntervalSince1970)
            }
            return SavedWindow(bounds: .init(x: b.origin.x, y: b.origin.y, width: b.width, height: b.height), tabs: tabs)
        }
        if !saved.isEmpty { lastSaved = SavedSession(windows: saved) }
        guard let session = lastSaved else { return }
        do {
            try FileManager.default.createDirectory(at: sessionURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
            try enc.encode(session).write(to: sessionURL, options: .atomic) // a kill mid-write must not leave half a file
        } catch {}
    }

    private func restoreSession() {
        var session: SavedSession?
        for url in [sessionURL, legacySessionURL] {
            if let data = try? Data(contentsOf: url) {
                // the Electron file may be {windows:[…]} or legacy {tabs:[…]}
                if let s = try? JSONDecoder().decode(SavedSession.self, from: data), !s.windows.isEmpty { session = s; break }
                if let one = try? JSONDecoder().decode(SavedWindow.self, from: data), !one.tabs.isEmpty {
                    session = SavedSession(windows: [one]); break
                }
            }
        }
        guard let session, !session.windows.isEmpty else { newWindow(); return }
        // single-window app: every saved window's tabs land in the one window
        var rect: NSRect?
        for w in session.windows {
            guard let b = w.bounds else { continue }
            let r = NSRect(x: b.x, y: b.y, width: b.width, height: b.height)
            if onScreen(r) { rect = r; break }
        }
        let wc = newWindow(bounds: rect, withTab: false)
        var activeTabId: Int?
        for w in session.windows {
            for t in w.tabs where t.cwd != nil {
                let isShellName = t.title?.range(of: "^shell \\d+$", options: .regularExpression) != nil
                let tab = wc.addTab(TabOptions(cwd: t.cwd, cmd: t.cmd,
                                               title: t.cmd != nil ? t.title : nil,
                                               shownTitle: isShellName ? nil : t.title,
                                               restoreCmd: t.cmd,
                                               // an agent's last message says it best; a shell has only its saved time
                                               lastActivity: t.cmd.flatMap { TranscriptReader.lastMessage(cmd: $0, cwd: t.cwd) }
                                                   ?? t.lastActive.map(Date.init(timeIntervalSince1970:))), activateIt: false)
                if t.active == true, activeTabId == nil { activeTabId = tab.id }
            }
        }
        if wc.tabs.isEmpty { wc.addTab(); wc.defaultTabId = wc.activeId }
        else { wc.activate(activeTabId ?? wc.tabs[0].id) }
    }

    /// Use saved bounds only if a meaningful part would land on a connected display.
    private func onScreen(_ b: NSRect) -> Bool {
        guard b.width > 0, b.height > 0 else { return false }
        return NSScreen.screens.contains { s in
            let a = s.visibleFrame
            let ix = min(b.maxX, a.maxX) - max(b.minX, a.minX)
            let iy = min(b.maxY, a.maxY) - max(b.minY, a.minY)
            return ix >= 120 && iy >= 80
        }
    }
}
