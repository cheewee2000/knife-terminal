import Foundation

// ─── The kanban board's tasks ───

/// A line of work assigned to one project; its agent session does it.
public struct BoardTask: Codable, Identifiable, Equatable, Sendable {
    /// to-do → queued (asked to start; waits while its session is busy) → started → done
    public enum State: String, Codable, Sendable { case todo, queued, started, done }

    public var id: String
    public var text: String
    public var project: String   // the folder it runs in
    public var state: State
    public var result: String?   // the agent's last words when its turn ended
    public var doneAt: Date?
    public var steps: String?    // the agent's checklist for it, as written: "- [ ] step" / "- [x] step" lines
    public var session: String?  // set on a card that is a session's last turn rather than a task from the board

    public init(text: String, project: String) {
        id = UUID().uuidString
        self.text = text
        self.project = project
        state = .todo
    }
}

public extension BoardTask {
    /// The agent's checklist, a line per step; anything that is not a "- [ ]" / "- [x]" line is skipped.
    var checklist: [(done: Bool, text: String)] {
        (steps ?? "").split(separator: "\n").compactMap { line in
            line.firstMatch(of: #/^\s*[-*]\s*\[([ xX])\]\s*(.+)$/#).map { ($0.1 != " ", String($0.2)) }
        }
    }

    /// "3 of 7 · the step it is on"; nil until there is a checklist.
    var progress: String? {
        let c = checklist
        guard !c.isEmpty else { return nil }
        return "\(c.filter(\.done).count) of \(c.count)" + (c.first { !$0.done }.map { " · " + $0.text } ?? "")
    }
}

public extension Array where Element == BoardTask {
    /// What may start now: the first queued task of each project with none running. A session
    /// takes one task at a time — the end of its turn is how a task is known to be done.
    func next() -> [BoardTask] {
        var taken = Set(filter { $0.state == .started }.map(\.project))
        return filter { $0.state == .queued && taken.insert($0.project).inserted }
    }

    /// The turn in `project`'s session ended: what was started there is done. False when nothing was.
    mutating func finish(project: String, result: String?, at date: Date = Date()) -> Bool {
        var any = false
        for i in indices where self[i].project == project && self[i].state == .started {
            self[i].state = .done
            self[i].result = result
            self[i].doneAt = date
            any = true
        }
        return any
    }

    /// A session's turn ended outside any task: it stays in done as one card per session — what was
    /// asked, what came back — replaced by that session's next turn.
    mutating func record(session: String, text: String, project: String, result: String?, at date: Date = Date()) {
        removeAll { $0.session == session && $0.state == .done }
        var t = BoardTask(text: text, project: project)
        t.session = session; t.state = .done; t.result = result; t.doneAt = date
        append(t)
    }
}
