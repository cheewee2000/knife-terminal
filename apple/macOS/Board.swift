import SwiftUI
import KnifeKit

// ─── Board: tasks per project, what is waiting on you, what is running ───
// to do · working · needs you · done. A task belongs to a project and is done by that project's
// agent session: typed into the one already open, or into a new Claude tab when there is none.
// Every other session is a card too while it works or has a menu up, so each decision anywhere
// is on the board. A turn that ends is done; only a question or permission prompt needs you.

@MainActor
final class Board: ObservableObject {
    static let shared = Board()
    @Published private(set) var tasks: [BoardTask] = []
    private var taskTurn = Set<Int>()   // tabs whose last finished turn was a task: its card is the done one
    private let url = URL(fileURLWithPath: Manifest.dir + "/board.json")

    private init() {
        tasks = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([BoardTask].self, from: $0) } ?? []
        // quitting ended every turn that was running: what was started or waiting is to do again
        for i in tasks.indices where tasks[i].state == .started || tasks[i].state == .queued { tasks[i].state = .todo }
    }

    private func save() {
        let done = tasks.filter { $0.state == .done }
        if done.count > 50 { let old = Set(done.dropLast(50).map(\.id)); tasks.removeAll { old.contains($0.id) } }
        try? FileManager.default.createDirectory(atPath: Manifest.dir, withIntermediateDirectories: true)
        try? JSONEncoder().encode(tasks).write(to: url, options: .atomic)
    }

    func add(_ text: String, project: String, start: Bool) {
        var t = BoardTask(text: text, project: project)
        if start { t.state = .queued }
        tasks.append(t)
        save(); pump()
    }

    func remove(_ id: String) {
        tasks.removeAll { $0.id == id }
        try? FileManager.default.removeItem(atPath: Self.stepsFile(id))
        save()
    }

    // ─── The agent's checklist: asked for with the task, read off disk into its card ───

    static func stepsFile(_ id: String) -> String { Manifest.dir + "/steps/\(id).md" }

    /// What is typed for a task: its text, and a request to keep a checklist the card can show.
    // ponytail: outside the project so no repo is littered; an agent not in auto / bypass mode asks before writing there.
    static func brief(_ t: BoardTask) -> String {
        t.text + " (Knife board: before starting, write your plan to \(stepsFile(t.id)) as a checklist, one \"- [ ] step\" line per step, 3 to 8 steps."
            + " When a step is finished, change its line to \"- [x] step\". Don't mention the checklist in your reply.)"
    }

    private func readSteps() {
        for i in tasks.indices where tasks[i].state == .started {
            if let s = try? String(contentsOfFile: Self.stepsFile(tasks[i].id), encoding: .utf8), s != tasks[i].steps { tasks[i].steps = s }
        }
    }

    /// A checklist file lives only while its task runs; the task keeps the text.
    private func sweep() {
        for t in tasks where t.state != .started { try? FileManager.default.removeItem(atPath: Self.stepsFile(t.id)) }
    }
    func clearDone() { tasks.removeAll { $0.state == .done }; save() }

    /// A card's button, or the card dropped on a column: back to to-do, start (`queued`), or done.
    func move(_ id: String, to state: BoardTask.State) {
        guard let i = tasks.firstIndex(where: { $0.id == id }), tasks[i].state != state,
              !(state == .queued && tasks[i].state == .started) else { return }
        tasks[i].state = state
        tasks[i].doneAt = state == .done ? Date() : nil
        if state != .done { tasks[i].result = nil; tasks[i].steps = nil }
        sweep(); save(); pump()
    }

    /// The open agent session a project's tasks go to: a tab of this Mac in that folder with an agent in front.
    func session(for path: String) -> TabModel? {
        AppModel.shared.windows.flatMap(\.tabs).first {
            $0.opts.guest == nil && !$0.agents.isEmpty && !$0.atPrompt && ($0.opts.cwd == path || $0.currentCwd == path)
        }
    }

    /// Start what is queued (see `next()`): typed into the project's session once it is free,
    /// or handed to a new Claude tab as its first prompt.
    private func pump() {
        var started = false
        try? FileManager.default.createDirectory(atPath: Manifest.dir + "/steps", withIntermediateDirectories: true)
        for t in tasks.next() {
            try? FileManager.default.removeItem(atPath: Self.stepsFile(t.id)) // a checklist left by a run that was cut short
            if let tab = session(for: t.project) {
                // ponytail: `working` drops when you type into a tab mid-turn; a task sent then is queued by
                // Claude and the earlier turn's Stop marks it done. Tie tasks to UserPromptSubmit if that bites.
                guard !tab.working, ScreenPrompt.parse(tab.view.plainScreen()) == nil else { continue } // busy: the next look tries again
                tab.view.typeLine(Self.brief(t))
            } else {
                Projects.touch(t.project)
                let first = (t.text.hasPrefix("-") ? " " : "") + Self.brief(t) // a leading dash would read as an option
                (AppModel.shared.frontWindow() ?? AppModel.shared.newWindow(withTab: false))
                    .addTab(TabOptions(cwd: t.project, cmd: "claude " + shellQuote(first),
                                       title: (t.project as NSString).lastPathComponent, restoreCmd: "claude -c"), activateIt: false)
            }
            if let i = tasks.firstIndex(where: { $0.id == t.id }) { tasks[i].state = .started; tasks[i].steps = nil; started = true }
        }
        if started { save() }
    }

    /// A turn ended in `tab` (AppModel, at Stop): the tasks started in it are done, and the next queued one goes in.
    func turnEnded(_ tab: TabModel) {
        readSteps()
        var any = false
        for p in Set(tasks.filter { $0.state == .started }.map(\.project)) where session(for: p) === tab {
            if tasks.finish(project: p, result: AppModel.gist(tab.lastReply)) { any = true }
        }
        if any { taskTurn.insert(tab.id) } else {
            taskTurn.remove(tab.id)
            let asked = (tab.lastPrompt ?? tab.title).trimmingCharacters(in: .whitespacesAndNewlines)
            tasks.record(session: Self.key(tab), text: asked.count > 300 ? String(asked.prefix(299)) + "…" : asked,
                         project: tab.sessionCwd ?? tab.opts.cwd ?? tab.currentCwd ?? "", result: AppModel.gist(tab.lastReply))
        }
        sweep(); save(); pump()
    }

    /// What a session's done card is filed under: the agent's session, so a restored tab finds its card again.
    static func key(_ tab: TabModel) -> String { tab.sessionId ?? tab.transcriptPath ?? "tab-\(tab.id)" }

    // ─── What the board shows ───

    struct Card: Identifiable {
        let id: String
        var task: BoardTask?
        var tab: TabModel?
        var prompt: ScreenPrompt?   // the menu up in its session: the decision
    }
    struct Columns { var todo: [Card] = [], working: [Card] = [], needs: [Card] = [], done: [Card] = [] }

    /// One look at every task and session, starting whatever was waiting on a busy session.
    // ponytail: reads each session's screen on every look (1 s while the board is up); cache per tab if it shows in a profile.
    func look() -> Columns {
        pump(); readSteps()
        var c = Columns(), shown = Set<Int>()
        let tabs = AppModel.shared.windows.flatMap(\.tabs)
        let prompts = Dictionary(tabs.compactMap { t in ScreenPrompt.parse(t.view.plainScreen()).map { (t.id, $0) } }) { a, _ in a }
        let bySession = Dictionary(tabs.map { (Self.key($0), $0) }) { a, _ in a }
        for t in tasks {
            switch t.state {
            case .todo, .queued: c.todo.append(Card(id: t.id, task: t))
            case .done:
                let tab = t.session.flatMap { bySession[$0] }
                if let tab, tab.working || prompts[tab.id] != nil { continue } // at it again: its card is in working / needs you
                c.done.insert(Card(id: t.id, task: t, tab: tab), at: 0) // newest first
            case .started:
                let tab = session(for: t.project)
                if let tab { shown.insert(tab.id) }
                let p = tab.flatMap { prompts[$0.id] }
                if p != nil { c.needs.append(Card(id: t.id, task: t, tab: tab, prompt: p)) }
                else { c.working.append(Card(id: t.id, task: t, tab: tab)) }
            }
        }
        let kept = Set(tasks.compactMap { $0.state == .done ? $0.session : nil })
        for tab in tabs where !shown.contains(tab.id) {
            if let p = prompts[tab.id] { c.needs.append(Card(id: "tab-\(tab.id)", tab: tab, prompt: p)) }
            else if tab.working { c.working.append(Card(id: "tab-\(tab.id)", tab: tab)) }
            // a session of another Mac has no kept card: it shows while unread, as before
            else if tab.attention, !taskTurn.contains(tab.id), !kept.contains(Self.key(tab)) { c.done.insert(Card(id: "tab-\(tab.id)", tab: tab), at: 0) }
        }
        return c
    }
}

struct BoardPane: View {
    @ObservedObject var controller: KnifeWindowController
    @ObservedObject var board = Board.shared
    @ObservedObject var theme = AppModel.shared.theme
    @AppStorage("boardView") private var boardView = false
    @AppStorage("sidebarCollapsed") private var sidebarCollapsed = false
    @State private var columns = Board.Columns()
    @State private var draft = ""
    @State private var project = ""   // the folder the next task goes to
    @State private var projects: [Project] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("new task — Enter adds it to to do", text: $draft)
                    .textFieldStyle(.plain).font(mono(12))
                    .onSubmit { add(start: false) }
                Menu {
                    ForEach(projects) { p in Button(p.name) { project = p.path } }
                } label: {
                    Text((project.isEmpty ? "project" : (project as NSString).lastPathComponent) + " ▾")
                }
                .menuStyle(.button).menuIndicator(.hidden).fixedSize()
                .buttonStyle(FootButtonStyle(paper: paper))
                .help("the project this task is for")
                Button("add") { add(start: false) }.buttonStyle(FootButtonStyle(paper: paper))
                Button("add + start") { add(start: true) }.buttonStyle(FootButtonStyle(paper: paper))
                    .help("goes to the project's open session, or a new Claude tab")
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .padding(.leading, sidebarCollapsed ? 70 : 0) // clear of the traffic lights
            line.frame(height: 1)
            HStack(alignment: .top, spacing: 0) {
                column("to do", columns.todo, drop: .todo)
                line.frame(width: 1)
                column("working", columns.working, drop: .queued)
                line.frame(width: 1)
                column("needs you", columns.needs, drop: nil)
                line.frame(width: 1)
                column("done", columns.done, drop: .done)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            projects = Projects.list()
            let here = controller.activeTab.flatMap { $0.opts.cwd ?? $0.currentCwd }
            if project.isEmpty { project = projects.first { $0.path == here }?.path ?? projects.first?.path ?? "" }
            columns = board.look()
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in columns = board.look() }
        .onChange(of: board.tasks) { columns = board.look() }
    }

    private var paper: Color { Color(nsColor: theme.nsColor(theme.current.background)) }
    private var line: some View { Rectangle().fill(Color.primary.opacity(0.12)) }

    private func add(start: Bool) {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !project.isEmpty else { return }
        board.add(t, project: project, start: start)
        draft = ""
    }

    private func open(_ tab: TabModel) {
        AppModel.shared.window(of: tab)?.activate(tab.id)
        boardView = false
    }

    private func column(_ title: String, _ cards: [Board.Card], drop: BoardTask.State?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("\(title) · \(cards.count)").font(mono(10)).foregroundStyle(theme.muted)
                Spacer(minLength: 0)
                if drop == .done, cards.contains(where: { $0.task != nil }) {
                    Button("clear") { board.clearDone() }.buttonStyle(.plain).font(mono(10)).foregroundStyle(theme.muted)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            ScrollView {
                LazyVStack(spacing: 8) { ForEach(cards) { card($0) } }
                    .padding(.horizontal, 10).padding(.bottom, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { ids, _ in
            guard let drop, let id = ids.first else { return false }
            board.move(id, to: drop) // a session's card is no task: nothing moves
            return true
        }
    }

    private func card(_ c: Board.Card) -> some View {
        let working = c.prompt == nil && (c.task?.state == .started || (c.task == nil && c.tab?.working == true))
        let live = [c.tab?.activity ?? "thinking", c.tab?.workingSince.map(Self.ago)].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(c.task.map { ($0.project as NSString).lastPathComponent } ?? c.tab?.title ?? "")
                    .font(mono(9)).foregroundStyle(theme.muted).lineLimit(1)
                Spacer(minLength: 0)
                if c.task?.state == .queued { Text("starts when its session is free").font(mono(9)).foregroundStyle(theme.faint) }
                if let m = c.tab?.opts.machine { Text(m).font(mono(9)).foregroundStyle(theme.faint) }
                if c.task?.state == .done, c.tab?.attention == true { Text("new").font(mono(9)) }
                if let d = c.task?.doneAt { Text(Self.ago(d)).font(mono(9)).foregroundStyle(theme.faint) }
            }
            if let t = c.task { Text(t.text).font(mono(11)).fixedSize(horizontal: false, vertical: true) }
            else if working, let p = c.tab?.lastPrompt { Text(p).font(mono(11)).lineLimit(4) } // what it was asked
            if let t = c.task, t.state == .done { // the plan it worked through, as it left it
                ForEach(Array(t.checklist.prefix(8).enumerated()), id: \.offset) { _, s in
                    Text((s.done ? "[x] " : "[ ] ") + s.text).font(mono(10)).foregroundStyle(theme.muted).lineLimit(1)
                }
            }
            if let p = c.prompt, let tab = c.tab {
                decision(p, tab, c.id)
            } else if working {
                HStack(spacing: 6) {
                    PulseDot(color: Color(red: 0xB1 / 255.0, green: 0xA5 / 255.0, blue: 0x7E / 255.0), size: 6)
                    Text(c.task?.progress ?? live).font(mono(10)).foregroundStyle(theme.muted).lineLimit(2) // "3 of 7 · the step it is on"
                }
                if c.task?.progress != nil { Text(live).font(mono(9)).foregroundStyle(theme.faint).lineLimit(1).padding(.leading, 12) }
            } else if let r = c.task?.result ?? (c.task == nil ? c.tab.map({ AppModel.gist($0.lastReply) }) : nil), !r.isEmpty {
                Text(r).font(mono(10)).foregroundStyle(theme.muted).lineLimit(4)
            }
            HStack(spacing: 6) {
                if let t = c.task {
                    if t.state == .todo { Button("start") { board.move(t.id, to: .queued) } }
                    if t.state == .queued { Button("hold") { board.move(t.id, to: .todo) } }
                    if t.state == .started { Button("done") { board.move(t.id, to: .done) } }
                    if t.state == .done { Button("again") { board.move(t.id, to: .todo) } }
                }
                if let tab = c.tab ?? c.task.flatMap({ $0.state == .done ? board.session(for: $0.project) : nil }) {
                    Button("open") { open(tab) }
                }
                Spacer(minLength: 0)
                if let t = c.task { Button("×") { board.remove(t.id) }.help("delete this task") }
            }
            .buttonStyle(FootButtonStyle(paper: paper))
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(paper)
        .overlay(Rectangle().stroke(Color.primary.opacity(c.prompt != nil ? 0.9 : 0.35), lineWidth: 1))
        .draggable(c.id)
    }

    /// "40s", "12m", "3h", "2d": how long a turn has run, or how long ago it ended.
    static func ago(_ d: Date) -> String {
        let s = max(0, Int(Date().timeIntervalSince(d)))
        return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m" : s < 86400 ? "\(s / 3600)h" : "\(s / 86400)d"
    }

    /// The menu up in the card's session — a question, a permission prompt — answered from here.
    @ViewBuilder
    private func decision(_ p: ScreenPrompt, _ tab: TabModel, _ id: String) -> some View {
        if let t = p.title { Text(t).font(mono(10)).foregroundStyle(theme.muted) }
        ForEach(Array(p.body.suffix(4).enumerated()), id: \.offset) { _, s in
            Text(s).font(mono(10)).lineLimit(3)
        }
        ForEach(p.options.indices, id: \.self) { i in
            Button {
                tab.view.pick(i + 1, of: p)
                if !p.multiSelect { columns.needs.removeAll { $0.id == id } } // answered; the next look confirms
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(i + 1)")
                    Text(p.options[i])
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(FootButtonStyle(paper: paper, wrap: true))
        }
        if p.multiSelect {
            Button("next →") { tab.view.press([ScreenPrompt.multiSelectSubmit]) }
                .buttonStyle(FootButtonStyle(paper: paper))
        }
    }
}
