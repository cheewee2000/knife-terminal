import AppKit
import SwiftTerm
import KnifeKit

struct TabOptions {
    var cwd: String?
    var cmd: String?
    var title: String?       // fixed title (project name, "man ls", …) — OSC titles don't override it
    var shownTitle: String?   // restored display title
    var restoreCmd: String?
    var guest: String?       // a session shared with us (collaborative mode): mirrored tab id, no local process
    var machine: String?     // set on a guest that is one of our own other Macs' sessions: which Mac runs it
    var lastActivity: Date? = Date() // a tab opened to work in starts active; a restored one gets its saved time
}

@MainActor
final class TabModel: NSObject, ObservableObject, Identifiable {
    let id: Int
    let view: KnifeTermView
    @Published var emoji: String
    var opts: TabOptions // cmd/restoreCmd follow the tab when its agents change
    @Published var title: String
    @Published var working = false {
        didSet {
            guard working != oldValue else { return }
            workingSince = working ? Date() : nil
            if !working { activity = nil; idleSince = Date() }
            lastActivity = Date()
        }
    }
    /// Last typed into, or its agent started or ended a turn: active for a day after, then dormant.
    /// A mirrored session: its host's. Not @Published: it moves on every keystroke.
    lazy var lastActivity: Date? = opts.lastActivity
    /// Its section of the sidebar.
    var group: SessionGroup { .of(needsYou: attention || needsYou || askPending, working: working, lastActive: lastActivity) }
    var idleSince: Date?       // when its last turn ended
    @Published var remoteNote: String? // a guest tab: what was typed here and its Mac has not shown yet (Collab.note)
    var needsYou = false       // a permission prompt is up (its Notification), until the next hook event

    /// The sidebar's word for the tab: "working 4m", "needs you", "done 2h" until looked at (then just "2h"), "limit".
    var statusText: String? {
        if limited { return "limit" }
        if needsYou || askPending { return "needs you" }
        if working { return "working" + (workingSince.map { " " + BoardPane.ago($0) } ?? "") }
        return idleSince.map { (attention ? "done " : "") + BoardPane.ago($0) }
    }

    /// A copy of this Claude session in a tab of its own: the same context, a new session id.
    var fork: TabOptions? {
        guard agents == [.claude], opts.guest == nil, let sid = sessionId else { return nil }
        return TabOptions(cwd: sessionCwd ?? currentCwd ?? opts.cwd, cmd: "claude --resume \(sid) --fork-session",
                          title: opts.title, restoreCmd: "claude -c")
    }
    var workingSince: Date?    // when this turn began, for the board's elapsed time
    var lastPrompt: String?    // what the turn was asked (UserPromptSubmit)
    var activity: String?      // the tool it is running now (PreToolUse): "Bash · make mac"
    @Published var attention = false
    /// Looked at: "waiting for you" goes — on the Mac running it too, when this mirrors a session there.
    func seen() { attention = false; Collab.shared.seen(self) }
    /// The agent running here: its "<model> · <effort>" as of the latest turn, and whether it is
    /// Codex. nil in a plain shell. Kept by the footer's model button while the tab is active.
    @Published var agent: (label: String?, codex: Bool)?
    var limited = false {      // the turn ended on a usage limit (StopFailure rate_limit)
        didSet { if limited { armResume() } else { disarmResume() } }
    }
    var sessionId: String?     // claude's session, from its hooks — restore resumes exactly this one
    var sessionCwd: String?    // where that session started (SessionStart) — its worktree, under `claude --worktree`; resume runs there
    var transcriptPath: String? // the agent's live transcript, from its hooks — the chat view reads exactly this one
    var lastReply: String?     // claude's last message at Stop, for the push
    @Published var agents: [Agent] = [] // what this tab runs: one CLI, a debate's list, or none (plain shell)
    @Published var mode: TeamMode = .auto // with two or more agents: decide per prompt, always debate, or always work together
    var used: Set<Agent> = []           // agents this tab has run, so switching back resumes instead of starting over
    let stamp = Int(Date().timeIntervalSince1970) // names this tab's debate history
    var cols = 80
    var rows = 25
    var lastReportedCwd: String? // OSC 7, when the shell emits it

    var shellPid: pid_t { view.process?.shellPid ?? 0 }

    /// Current working directory of the shell, for session restore + context files.
    var currentCwd: String? {
        let pid = shellPid
        guard pid > 0 else { return lastReportedCwd }
        return Self.cwdOf(pid: pid) ?? lastReportedCwd
    }

    /// The kernel knows the shell's cwd: proc_pidinfo costs microseconds where
    /// spawning lsof costs ~100ms. lsof stays as the fallback.
    nonisolated static func cwdOf(pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size {
            let s = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if !s.isEmpty { return s }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-a", "-p", String(pid), "-d", "cwd", "-Fn"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let out = String(data: data, encoding: .utf8) else { return nil }
        for line in out.split(separator: "\n") where line.hasPrefix("n") {
            return String(line.dropFirst())
        }
        return nil
    }

    init(id: Int, opts: TabOptions) {
        self.id = id
        self.opts = opts
        self.emoji = opts.cwd != nil ? Emoji.forPath(opts.cwd) : "🔪"
        self.title = opts.shownTitle ?? opts.title ?? (opts.cwd.map { ($0 as NSString).lastPathComponent } ?? "shell \(id)")
        self.view = KnifeTermView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        super.init()
        agents = Agent.detect(opts.restoreCmd ?? opts.cmd)
        used = Set(agents)
        let launch = opts.cmd.map { Agent.launcherBody($0) ?? $0 }
        if let m = launch?.firstMatch(of: #/KNIFE_MODE=([a-z]+)/#), let was = TeamMode(rawValue: String(m.1)) { mode = was }
        view.processDelegate = self
        AppModel.shared.theme.style(terminal: view)

        var env = Self.shellEnvironment()
        AgentAuth.apply(to: &env) // per-agent sign-in choice: plan login vs API key (Agent Accounts)
        AgentAuth.wrapShell(&env, shell: Self.userShell()) // …and again after the shell's own startup files
        env["KNIFE_TAB"] = String(id)
        let envList = env.map { "\($0.key)=\($0.value)" }

        let shell = Self.userShell()
        var cwd = opts.cwd ?? NSHomeDirectory()
        if !FileManager.default.fileExists(atPath: cwd) { cwd = NSHomeDirectory() }
        if opts.guest == nil {
            view.startProcess(executable: shell, args: ["-l"], environment: envList, execName: nil, currentDirectory: cwd)
        }
        if let cmd = opts.cmd, opts.guest == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self else { return }
                let was = self.lastActivity
                self.view.send(txt: cmd + "\r")
                // reopening is not typing: this lands after the onUserInput the send just queued
                DispatchQueue.main.async { self.lastActivity = was }
            }
        }
        view.onUserInput = { [weak self] in
            guard let self else { return }
            self.lastActivity = Date()
            self.limited = false
            if self.askIdle != nil { self.armAsk() } // a key while a question is up restarts its idle clock
            if self.working || self.attention {
                self.working = false; self.attention = false
                AppModel.shared.tabStateChanged(self)
            }
        }
        view.onBell = { [weak self] in
            guard let self else { return }
            AppModel.shared.bellRang(in: self)
        }
        view.onOutput = { [weak self] in
            guard let self else { return }
            if self.sessionPid == 0 { self.sessionPid = self.shellPid } // remembered for terminate(), when the shell may already be gone
            AppModel.shared.sync?.tabOutput(self)
        }
    }

    /// What a shell we start inherits, for tabs and mini terminals alike: the launcher's
    /// terminal identity scrubbed (launched from Ghostty the app inherits
    /// TERM_PROGRAM=ghostty, GHOSTTY_*, and a TERMINFO with only xterm-ghostty —
    /// shell integrations keyed on those would misfire).
    static func shellEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CLAUDE_CODE_") && !$0.key.hasPrefix("GHOSTTY_") }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "KnifeTerminal"
        env["TERM_PROGRAM_VERSION"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        env["TERMINFO"] = nil
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        return env
    }

    nonisolated static func userShell() -> String {
        if let pw = getpwuid(getuid()), let sh = pw.pointee.pw_shell, let s = String(validatingUTF8: sh), !s.isEmpty { return s }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    /// Everything started in this tab is in the shell's session, even helpers that
    /// were reparented to launchd. SwiftTerm only signals the shell, so a helper
    /// that never handles SIGHUP (a busy-looping MCP server) outlives the tab.
    /// Session, not tty: once the shell exits the kernel detaches the tty from
    /// what it left behind, but the session id stays.
    private var sessionPid: pid_t = 0
    static func pids(inSession sid: pid_t) -> [pid_t] {
        guard sid > 0 else { return [] }
        var buf = [pid_t](repeating: 0, count: 8192)
        let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &buf, Int32(buf.count * MemoryLayout<pid_t>.size))
        return buf.prefix(max(0, Int(bytes)) / MemoryLayout<pid_t>.size).filter { $0 > 0 && getsid($0) == sid }
    }

    /// True when the shell itself is in the foreground (no agent running in front of it).
    var atPrompt: Bool {
        guard let fd = view.process?.childfd, fd >= 0, shellPid > 0 else { return true }
        return tcgetpgrp(fd) == shellPid
    }

    /// Change what this tab runs *in place*: the running agent is stopped, `command` is typed into the same
    /// shell, and the terminal — scrollback, cwd, claude's session — is left exactly as it is.
    func switchAgents(to set: [Agent], command: String?, restore: String?) {
        // Claude's TUI lives on the terminal's alternate screen, which vanishes when it exits — so what was
        // on it is replayed from its transcript into the normal screen, where it stays in scrollback.
        let leavingClaude = agents == [.claude]
        let src = TranscriptReader.source(for: self, cwd: currentCwd ?? opts.cwd)
        agents = set; used.formUnion(set)
        opts.cmd = command; opts.restoreCmd = restore
        view.keepScrollback = true // the incoming agent's startup clear must not wipe the tab
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.view.keepScrollback = false }
        Task {
            let replay = leavingClaude ? await Task.detached { Self.replay(of: src) }.value : nil
            stopForeground { [weak self] in
                guard let self else { return }
                if let replay { self.view.getTerminal().feed(text: replay); self.view.send(txt: "\r") } // fresh prompt below it
                DispatchQueue.main.asyncAfter(deadline: .now() + (replay == nil ? 0 : 0.4)) { [weak self] in
                    if let command { self?.view.send(txt: command + "\r") }
                    AppModel.shared.saveSessionSoon()
                }
            }
        }
    }

    /// The tail of the Claude conversation as terminal text (orange gutter, like the multi-agent view).
    nonisolated static func replay(of src: TranscriptReader.Source) -> String? {
        guard let msgs = TranscriptReader.chat(src)?.msgs else { return nil }
        let recent = msgs.filter { $0.kind != .tool && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.suffix(14)
        guard !recent.isEmpty else { return nil }
        let orange = "\u{1b}[38;5;208m", dim = "\u{1b}[2m", bold = "\u{1b}[1m", off = "\u{1b}[0m"
        var out = "\r\n\(dim)── earlier in this tab: the Claude conversation (last \(recent.count) messages) ──\(off)\r\n"
        for m in recent {
            var t = m.text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\r\n", with: "\n")
            if t.count > 1500 { t = String(t.prefix(1500)) + " …" }
            let body = t.replacingOccurrences(of: "\n", with: "\r\n")
            out += m.kind == .user ? "\(orange)\(bold)›\(off) \(bold)\(body)\(off)\r\n\r\n" : "\(orange)▌\(off) \(body)\r\n\r\n"
        }
        return out + "\(dim)── end of the Claude conversation ──\(off)\r\n"
    }

    /// SIGTERM the foreground process group (the agent, or the debate loop and its agents), wait for the
    /// shell prompt, undo any terminal modes the agent left on, then call `done`.
    private func stopForeground(_ done: @escaping () -> Void) {
        guard !atPrompt, let fd = view.process?.childfd else { return done() }
        let pg = tcgetpgrp(fd)
        if pg > 0 { kill(-pg, SIGTERM) }
        var tries = 0
        func poll() {
            tries += 1
            if atPrompt || tries > 25 {
                if !atPrompt, pg > 0 { kill(-pg, SIGKILL) }
                // mouse / focus reporting and a hidden cursor — what an agent can leave on. Nothing that moves the
                // cursor or clears (no margin reset, no screen switch): the scrollback must survive.
                view.getTerminal().feed(text: "\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l\u{1b}[?1004l\u{1b}[?25h")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: done) // let the shell draw its prompt first
            } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: poll) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: poll)
    }

    func terminate() {
        if sessionPid == 0 { sessionPid = shellPid }
        Self.terminate(view.process, session: sessionPid)
    }

    /// Hang up a shell and make sure nothing it started outlives it (tabs and mini terminals).
    static func terminate(_ process: LocalProcess?, session sid: pid_t) {
        let left = pids(inSession: sid)
        process?.terminate()
        guard !left.isEmpty else { return }
        // Give them 2s to exit on SIGHUP, then SIGKILL whatever is left. A
        // detached sh, so the sweep still runs when the app itself is quitting.
        // ponytail: kills by pid after 2s (pid reuse is theoretically possible), and
        // takes nohup'd jobs with it; re-check the session per pid if either ever bites.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 2; kill -9 \(left.map(String.init).joined(separator: " ")) 2>/dev/null"]
        try? p.run()
    }

    /// `/model opus`, `/effort high`: a settings command typed into Claude Code from a menu, a
    /// shortcut or the phone. Ctrl+S around it stashes a half-typed prompt and brings it back,
    /// so the draft is not sent along with the command. One at a time: a second waits out the
    /// first's restore, or its stash would be that restore. Refused while a question or
    /// permission prompt is up — the Enter would answer it.
    // ponytail: the restore is a fixed 1s later; if /model stops on its cache warning the draft
    // stays stashed (Ctrl+S brings it back). Watch the screen for the prompt if that bites.
    func agentCommand(_ line: String) {
        if view.remoteSend != nil { view.typeLine(line); return } // a guest tab: the Mac running it does all this
        let wait = max(agentFreeAt.timeIntervalSinceNow, view.typing ? 0.3 : 0)
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.agentCommand(line) }
            return
        }
        guard ScreenPrompt.parse(view.plainScreen()) == nil else { NSSound.beep(); return }
        agentFreeAt = Date(timeIntervalSinceNow: 1.3)
        view.send(txt: "\u{13}")
        view.typeLine(line)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.view.send(txt: "\u{13}") }
    }
    private var agentFreeAt = Date.distantPast

    // ─── Resume at reset: a turn that ended on the usage limit picks up by itself once the limit
    // lifts — "continue" typed a minute after the time Claude Code's limit line names ("… resets
    // 11pm (America/New_York)"). A key in the tab or a new turn clears `limited` and calls it off;
    // the footer's `limit:` button turns the whole thing off. Wall-clock deadline: a Mac asleep at
    // the reset resumes when it wakes.
    // ponytail: the timer lives in memory — quit Knife before the reset and the tab waits for you.
    private var resumeTimer: DispatchWorkItem?
    @Published var resumeAt: Date? // when "continue" goes in; the footer shows it
    static var resumeAtReset: Bool { UserDefaults.standard.object(forKey: "resumeAtReset") as? Bool ?? true }

    private func armResume() {
        disarmResume()
        guard opts.guest == nil, Self.resumeAtReset else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2)) // the limit line lands in the transcript about when the hook fires
            let src = TranscriptReader.source(for: self, cwd: currentCwd ?? opts.cwd)
            let last = await Task.detached { TranscriptReader.chat(src)?.msgs.last { $0.kind == .assistant }?.text }.value
            guard limited, resumeTimer == nil, let reset = last.flatMap({ UsageLimit.resetDate(in: $0) }) else { return }
            let at = reset.addingTimeInterval(60)
            let w = DispatchWorkItem { [weak self] in
                guard let self, self.limited, Self.resumeAtReset else { return }
                self.resumeTimer = nil; self.resumeAt = nil
                if ScreenPrompt.parse(self.view.plainScreen()) == nil { self.view.typeLine("continue") }
            }
            resumeTimer = w; resumeAt = at
            DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(0, at.timeIntervalSinceNow), execute: w)
        }
    }
    private func disarmResume() {
        resumeTimer?.cancel(); resumeTimer = nil
        if resumeAt != nil { resumeAt = nil }
    }

    // ─── Question auto-continue: an AskUserQuestion nobody touches for `questionTimeout` seconds
    // (default 300; `defaults write com.cwandt.knifeterminal questionTimeout -float 0` turns it off)
    // takes its first option — the recommended one — like Claude Code's own idle timeout, which
    // never runs under Remote Control. Only a picker whose options end in "Chat about this" is
    // answered, so permission prompts are never touched.
    private var askIdle: DispatchWorkItem?
    private var askPending = false
    @Published var askDeadline: Date? // when the pending question auto-picks; the footer counts down to it
    static var questionTimeout: TimeInterval { UserDefaults.standard.object(forKey: "questionTimeout") as? Double ?? 300 }

    func askStarted() { askPending = true; armAsk() }
    func askEnded() { askPending = false; askIdle?.cancel(); askIdle = nil; askDeadline = nil }

    private func armAsk() {
        askIdle?.cancel(); askDeadline = nil
        guard askPending, Self.questionTimeout > 0 else { return }
        let w = DispatchWorkItem { [weak self] in self?.askIdle = nil; self?.askDeadline = nil; self?.autoAnswer(ticks: 6, last: nil) }
        askIdle = w
        askDeadline = Date(timeIntervalSinceNow: Self.questionTimeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.questionTimeout, execute: w)
    }

    /// 1 picks the first option (a lone single-select submits on it); a later question or the
    /// review screen follows a second later, where 1 picks or submits again. ponytail: a
    /// multi-select question shows the same title after the toggle, so the loop stops there.
    private func autoAnswer(ticks: Int, last: String?) {
        guard askPending, ticks > 0, let p = ScreenPrompt.parse(view.plainScreen()),
              p.options.last?.hasPrefix("Chat about this") == true || p.options.first == "Submit answers", // the review screen
              p.title != last else { return }
        view.send(txt: "1")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.autoAnswer(ticks: ticks - 1, last: p.title) }
    }
}

extension TabModel: LocalProcessTerminalViewDelegate {
    nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.cols = newCols; self.rows = newRows
            AppModel.shared.sync?.tabOutput(self)
        }
    }

    nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.opts.title == nil, !title.isEmpty {
                self.title = title
                AppModel.shared.tabStateChanged(self)
            }
        }
    }

    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        DispatchQueue.main.async { [weak self] in
            if let directory, let url = URL(string: directory), url.isFileURL { self?.lastReportedCwd = url.path }
        }
    }

    nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            AppModel.shared.processExited(tabId: self.id)
        }
    }
}
