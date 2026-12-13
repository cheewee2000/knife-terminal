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
}
