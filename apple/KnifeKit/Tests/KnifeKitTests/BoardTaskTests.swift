import XCTest
@testable import KnifeKit

final class BoardTaskTests: XCTestCase {
    // two tasks queued in one project run one after the other; another project's runs alongside
    func testOneTaskPerSessionAtATime() {
        var tasks = [BoardTask(text: "a", project: "/p"), BoardTask(text: "b", project: "/p"), BoardTask(text: "c", project: "/q")]
        for i in tasks.indices { tasks[i].state = .queued }
        XCTAssertEqual(tasks.next().map(\.text), ["a", "c"])

        tasks[0].state = .started
        tasks[2].state = .started
        XCTAssertEqual(tasks.next().map(\.text), [])   // "b" waits for "a"

        XCTAssertTrue(tasks.finish(project: "/p", result: "ok"))
        XCTAssertEqual(tasks.map(\.state), [.done, .queued, .started])
        XCTAssertEqual(tasks[0].result, "ok")
        XCTAssertEqual(tasks.next().map(\.text), ["b"])
        XCTAssertFalse(tasks.finish(project: "/p", result: nil))   // nothing running there now
    }

    func testChecklistProgress() {
        var t = BoardTask(text: "ship it", project: "/p")
        XCTAssertNil(t.progress)
        t.steps = "# plan\n- [x] read the code\n- [X] write the fix\n- [ ] run the tests\n* [ ] commit\nnotes"
        XCTAssertEqual(t.progress, "2 of 4 · run the tests")
        t.steps = "- [x] one\n- [x] two"
        XCTAssertEqual(t.progress, "2 of 2")
    }

    // a session's finished turns keep one done card: the latest
    func testSessionKeepsOneDoneCard() {
        var tasks = [BoardTask(text: "task", project: "/p")]
        tasks.record(session: "s1", text: "first", project: "/p", result: "a")
        tasks.record(session: "s2", text: "other", project: "/q", result: "b")
        tasks.record(session: "s1", text: "second", project: "/p", result: "c")
        XCTAssertEqual(tasks.map(\.text), ["task", "other", "second"])
        XCTAssertEqual(tasks.last?.state, .done)
        XCTAssertEqual(tasks.last?.result, "c")
    }
}
