import AppKit
import CloudKit
import KnifeKit

/// Mac side of the iOS mirror: publishes Tab records (coalesced), consumes
/// Input records, creates Alert records for push notifications, and runs the
/// phone's job requests. Several Macs may run Knife (tab ids are per-machine,
/// see Manifest.tabIdBase); the one with `executor` on takes the phone's
/// requests and forwards those whose project runs elsewhere ("@<machine>:…").
@MainActor
final class SyncPublisher {
    let cloud: CloudSync
    private var enabled = false
    static let launched = Date()

    /// The other Apple ID's zone this Mac joined (zone-wide share), if any — see CloudSync.hostZone.
    static var hostZone: SharedZone? {
        get { UserDefaults.standard.data(forKey: "knife.hostZone").flatMap { try? JSONDecoder().decode(SharedZone.self, from: $0) } }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "knife.hostZone") }
    }

    init() { cloud = CloudSync(role: "mac", hostZone: Self.hostZone); _ = Self.launched }

    func stop() {
        enabled = false
        pollTimer?.invalidate(); flushTimer?.invalidate()
    }
    var subReady = false
    private var dirty: Set<Int> = []          // tab ids with unpublished output
    private var deep: [Int: (count: Int, until: Date)] = [:] // tabs the phone asked for earlier messages of: how many, for how long
    private var typed = Set<String>()         // inputs already applied (tab, ts, text): a phone's retry is not typed twice
    private var flushTimer: Timer?
    private var pollTimer: Timer?
    private var lastFlush: [Int: Date] = [:]
    private let minInterval: TimeInterval = 1.5
    private var inFlight = false
    private var closedInFlight: Set<Int> = [] // tabs closed during the current flush

    func start() {
        // which CloudKit environment this binary talks to — a Development build can't see Production's schema or data
        let env = SecTaskCreateFromSelf(nil).flatMap {
            SecTaskCopyValueForEntitlement($0, "com.apple.developer.icloud-container-environment" as CFString, nil) } as? String
        CloudSync.log("launch: CloudKit environment \(env ?? "default")")
        Task { await setup() }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in // the wait when a silent push is held back
            Task { @MainActor in
                guard let sync = AppModel.shared.sync else { return }
                if sync.enabled {
                    if !sync.subReady {
                        sync.subReady = (try? await sync.cloud.ensureDatabaseSubscription()) != nil
                    }
                    await sync.consumeInputs()
                    await sync.publishProjectsIfChanged()
                } else { await sync.setup() }
            }
        }
    }

    /// Idempotent; retried by the poll timer while iCloud/container isn't ready
    /// (a freshly created container can take a few minutes to propagate).
    private var settingUp = false
    private func setup() async {
        guard !settingUp, !enabled else { return }
        settingUp = true
        defer { settingUp = false }
        guard await cloud.accountAvailable() else { return }
        do {
            try await cloud.ensureZone()
            try await cloud.clearStaleTabs()
            if !UserDefaults.standard.bool(forKey: "knife.legacyProjectsGone") {
                try await cloud.deleteLegacyProjectsRecord()
                UserDefaults.standard.set(true, forKey: "knife.legacyProjectsGone")
            }
            // Other Macs' project lists and the run-on tags (Manifest.remoteLists) live in
            // memory only, and an unchanged record never comes back through an incremental
            // fetch: read them by name. (1.4.0 re-walked the whole zone for this, which took
            // half an hour by 1.4.33 — and nothing from the phone was consumed meanwhile.)
            // A Mac that first published while this one was off arrives as a normal change.
            Manifest.remoteLists = try await cloud.fetchProjects(machines: Manifest.knownMachines() + [ProjectRef.whereMachine])
        } catch {
            NSLog("knife sync: setup failed (will retry): \(error)")
            return
        }
        enabled = true
        NSApp.registerForRemoteNotifications()
        do { try await cloud.ensureDatabaseSubscription(); subReady = true }
        catch { NSLog("knife sync: db subscription failed (poll still works): \(error)") }
        // publish whatever is already open
        for wc in AppModel.shared.windows { for t in wc.tabs { dirty.insert(t.id) } }
        scheduleFlush(after: 0.5)
        // the other Macs' sessions as they are now — the incremental fetch below only brings
        // the ones that change from here on
        do { Collab.shared.mirror(try await cloud.queryLive(since: nil).delta) }
        catch { CloudSync.log("other Macs' sessions not loaded: \(error)") }
        await consumeInputs()
        await publishProjectsIfChanged()
    }

    // ─── Project manifest: this machine's slice ───

    private var lastProjectsJSON: Data?
    func publishProjectsIfChanged() async {
        guard enabled else { return }
        let refs = Manifest.localRefs()
        Manifest.write(local: refs)
        guard let json = try? JSONEncoder().encode(refs), json != lastProjectsJSON else { return }
        do { try await cloud.saveProjects(refs, machine: Manifest.machine); lastProjectsJSON = json }
        catch { NSLog("knife sync: projects publish failed (will retry): \(error)") }
    }


    // ─── Publishing ───

    func tabOpened(_ tab: TabModel) { markDirty(tab.id, urgent: true) }
    func tabStateChanged(_ tab: TabModel) { markDirty(tab.id, urgent: true) }
    func tabOutput(_ tab: TabModel) { markDirty(tab.id, urgent: false) }

    func tabClosed(_ id: Int) {
        guard enabled else { return }
        dirty.remove(id)
        if inFlight { closedInFlight.insert(id) }
        Task { try? await cloud.deleteTabs([id]) } // failure logged by CloudSync
    }

    /// Hand a phone request to the Mac named `machine`: a new Open record it alone consumes.
    func forward(to machine: String, path: String) {
        guard enabled else { return }
        Task { try? await cloud.sendOpen(path: "@\(machine):" + path) }
    }

    func publishAlert(tabTitle: String, message: String, tabId: Int? = nil) {
        guard enabled else { return }
        Task { try? await cloud.publishAlert(tabTitle: tabTitle, message: message, tabId: tabId) }
    }

    /// Publish one tab right now (its record must exist before it can be shared). False when iCloud isn't up.
    func publishNow(_ tab: TabModel) async -> Bool {
        guard enabled else { return false }
        while inFlight { try? await Task.sleep(for: .milliseconds(50)) }
        dirty.insert(tab.id)
        await flush()
        return true
    }

    private func markDirty(_ id: Int, urgent: Bool) {
        guard enabled else { return }
        dirty.insert(id)
        let elapsed = Date().timeIntervalSince(lastFlush[id] ?? .distantPast)
        scheduleFlush(after: urgent ? 0.1 : max(0.1, minInterval - elapsed))
    }

    private func scheduleFlush(after delay: TimeInterval) {
        if let t = flushTimer, t.isValid, t.fireDate.timeIntervalSinceNow < delay { return }
        flushTimer?.invalidate()
        flushTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
            Task { @MainActor in await AppModel.shared.sync?.flush() }
        }
    }

    private func flush() async {
        guard enabled, !inFlight, !dirty.isEmpty else { return }
        inFlight = true
        var failed = false
        defer {
            inFlight = false
            closedInFlight.removeAll()
            // whatever was marked dirty while this was in flight had its timer fire into the
            // guard above and return; without this it waits for the tab's next output
            if !dirty.isEmpty { scheduleFlush(after: failed ? 10 : minInterval) }
        }
        let ids = dirty; dirty.removeAll()
        var snaps: [TabSnapshot] = []
        var sources: [TranscriptReader.Source] = []
        var order = 0
        for wc in AppModel.shared.windows {
            for tab in wc.tabs {
                defer { order += 1 }
                guard ids.contains(tab.id), tab.opts.guest == nil else { continue } // guest tabs are someone else's session
                let cwd = tab.lastReportedCwd ?? tab.opts.cwd
                snaps.append(TabSnapshot(tabId: tab.id, title: tab.title, emoji: tab.emoji,
                                         cwd: cwd, order: SessionGroup.pack(order: order, lastActive: tab.lastActivity),
                                         cols: tab.cols, rows: tab.rows,
                                         working: tab.working, attention: tab.attention,
                                         styled: tab.view.styledScreen()))
                sources.append(TranscriptReader.source(for: tab, cwd: cwd))
                lastFlush[tab.id] = Date()
            }
        }
        guard !snaps.isEmpty else { return }
        // transcripts are files (and, without a hook-reported path, directory scans): read them off the main thread
        let depths = snaps.map { s in deep[s.tabId].flatMap { $0.until > Date() ? $0.count : nil } ?? 50 }
        let chats = await Task.detached { zip(sources, depths).map { TranscriptReader.chatData($0, depth: $1) } }.value
        for i in snaps.indices { snaps[i].chat = chats[i] }
        do { try await cloud.saveTabs(snaps) }
        catch {
            failed = true
            for s in snaps where !closedInFlight.contains(s.tabId) { dirty.insert(s.tabId) } // retried by the defer above
        }
        // a tab closed while its snapshot was on the way up: the save landed after
        // tabClosed's delete and brought the record back, so delete it again
        let ghosts = snaps.map(\.tabId).filter(closedInFlight.contains)
        if !ghosts.isEmpty { try? await cloud.deleteTabs(ghosts) }
    }

    // ─── Consuming input from iOS ───

    func remotePushReceived() {
        Task { await consumeInputs() }
    }

    /// Typing is going between Macs: look every second for a while, not every 5 (silent pushes
    /// are held back for minutes at a time, and hardly reach the mini at all).
    func hurry() {
        hurryUntil = Date().addingTimeInterval(20)
        guard !hurrying else { return }
        hurrying = true
        Task {
            while enabled, hurryUntil > Date() {
                await consumeInputs()
                try? await Task.sleep(for: .seconds(1))
            }
            hurrying = false
        }
    }
    private var hurryUntil = Date.distantPast, hurrying = false

    private var consuming = false
    func consumeInputs() async {
        guard !consuming else { return } // poll + push overlap; one fetch at a time
        consuming = true
        defer { consuming = false }
        await Collab.shared.pull() // sessions shared with us: needs only the account, not our zone
        while await consumePage() {}
    }

    /// One page of zone changes; true when the server has more.
    private func consumePage() async -> Bool {
        guard enabled else { return false }
        guard let delta = try? await cloud.fetchChanges() else { return false } // failure already logged by CloudSync
        // other machines' manifest slices → merged file for the job runner
        if !delta.projects.isEmpty || !delta.deletedProjectRecordNames.isEmpty {
            for (name, refs) in delta.projects { Manifest.remoteLists[name] = refs }
            for name in delta.deletedProjectRecordNames { Manifest.remoteLists.removeValue(forKey: name) }
            Manifest.write(local: Manifest.localRefs())
        }
        if !delta.garbage.isEmpty { Task { try? await cloud.deleteRecords(delta.garbage) } }
        Collab.shared.mirror(delta) // our other Macs' sessions are tabs here too
        guard !delta.inputs.isEmpty || !delta.opens.isEmpty || !delta.closes.isEmpty || !delta.seens.isEmpty
        else { return delta.more }
        var consumed: [CKRecord.ID] = []   // another Mac's records stay for it to consume
        // A record for one of this Mac's tab ids is ours to delete even when the tab is gone;
        // one written before this launch is for a previous run's tab (ids restart) — never apply it.
        func target(_ tabId: Int, _ ts: Date, _ id: CKRecord.ID) -> TabModel? {
            guard Manifest.owns(tabId) else { return nil }
            consumed.append(id)
            return ts < Self.launched ? nil : AppModel.shared.tab(tabId)
        }
        // Taps and keys that queued up while this Mac was not looking arrive together. A menu
        // takes one answer (`answered`), and keys go out a gap apart, in the order they were typed
        // (`press` and `typeLine` share one queue): Claude Code reads a burst as pasted text —
        // seven taps on option 3 became the typed answer "3333333".
        var answered = Set<Int>()
        if typed.count > 2000 { typed.removeAll() }
        for input in delta.inputs {
            guard let tab = target(input.tabId, input.ts, input.recordID),
                  typed.insert("\(input.tabId)|\(input.ts.timeIntervalSince1970)|\(input.data.hashValue)").inserted else { continue }
            // a guest Mac sends several keystrokes in a record (Collab.send); the phone, one
            for text in input.data.split(separator: CloudSync.keySeparator).map(String.init) {
                let menu = text.count <= 12 ? ScreenPrompt.parse(tab.view.plainScreen()) : nil
                if let menu, !menu.multiSelect, menu.option(for: text) != nil, menu.cursor != nil || text.count == 1,
                   !answered.insert(tab.id).inserted { continue }
                if text.hasPrefix(CloudSync.imagePrefix) { // phone photo → temp file, path pasted (Claude attaches it)
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("knife-photos")
                    let url = dir.appendingPathComponent("\(UUID().uuidString.prefix(8)).jpg")
                    if let data = Data(base64Encoded: String(text.dropFirst(CloudSync.imagePrefix.count))),
                       (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
                       (try? data.write(to: url)) != nil {
                        tab.view.paste(url.path + " ")
                    }
                    continue
                }
                // a menu with no numbers (ScreenPrompt.cursor): the pick arrives as a digit from a card, or
                // typed and sent ("2", "yes") from a phone build that draws no card — arrows + Enter make it
                if let p = menu, p.cursor != nil, let n = p.option(for: text) {
                    tab.view.pick(n, of: p)
                } else if text.count > 1 && text.hasSuffix("\r") || text == "\r" && tab.view.typing {
                    let line = String(text.dropLast())
                    if line.wholeMatch(of: #/\/(model|effort) \S+/#) != nil { tab.agentCommand(line) } // the phone's model · effort menu
                    else { tab.view.typeLine(line) }   // composer text: typed, not pasted
                } else {
                    tab.view.press([text])
                }
            }
        }
        // phone asked to open a project → new tab running claude, mirrored back
        // "codex:<path>" picks Codex CLI — the Open record can't grow a cmd
        // field without a Production CloudKit schema deploy, so it rides in path
        // "job:<text>" is a request to route + run (see knife-job.sh)
        // "@<machine>:…" was forwarded by the executor to that Mac (its project runs there)
        let mine = "@" + Manifest.machine + ":"
        for open in delta.opens where !open.path.isEmpty {
            var path = open.path, forwarded = false
            if path.hasPrefix(mine) { path = String(path.dropFirst(mine.count)); forwarded = true }
            else if path.hasPrefix("@") || !AppModel.shared.executor { continue }
            consumed.append(open.recordID)
            // a request that sat a day (its Mac was off, or no Mac was taking requests) is dropped, not sprung on you
            if open.ts < Date().addingTimeInterval(-86_400) { CloudSync.log("dropped stale request: \(path.prefix(60))"); continue }
            if path.hasPrefix(CloudSync.jobPrefix) {
                AppModel.shared.dispatchJob(String(path.dropFirst(CloudSync.jobPrefix.count)), here: forwarded)
                continue
            }
            let project = path.hasPrefix("codex:") ? String(path.dropFirst(6)) : path
            switch forwarded ? nil : Manifest.merged.first(where: { $0.path == project })?.runOn {
            case "cloud":
                publishAlert(tabTitle: (project as NSString).lastPathComponent, message: "runs in the cloud — open it in the Claude app")
            case let machine? where machine != Manifest.machine:
                forward(to: machine, path: path)
            default:
                AppModel.shared.openProject(project, cmd: path.hasPrefix("codex:") ? "codex" : "claude")
            }
        }
        // phone asked to close a tab
        for close in delta.closes {
            guard let tab = target(close.tabId, close.ts, close.recordID) else { continue }
            AppModel.shared.window(of: tab)?.closeTab(tab.id)
        }
        // phone viewed a tab → its "waiting for you" flag is acknowledged
        for seen in delta.seens {
            guard let tab = target(seen.tabId, seen.ts, seen.recordID) else { continue }
            if seen.more { // 100 more each time it asks, for a quarter of an hour: every publish carries them
                let now = deep[tab.id].flatMap { $0.until > Date() ? $0.count : nil } ?? 50
                deep[tab.id] = (now + 100, Date().addingTimeInterval(900))
                markDirty(tab.id, urgent: true)
                continue
            }
            if tab.attention { tab.attention = false; tabStateChanged(tab) }
        }
        try? await cloud.deleteRecords(consumed)
        // phone typed → screen will change; make sure it mirrors back fast
        for input in delta.inputs where AppModel.shared.tab(input.tabId) != nil { markDirty(input.tabId, urgent: true); hurry() }
        return delta.more
    }
}
