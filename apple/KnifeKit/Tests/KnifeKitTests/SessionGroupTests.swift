import XCTest
@testable import KnifeKit

final class SessionGroupTests: XCTestCase {
    private struct S { let id: Int; let needs: Bool; let working: Bool; let hoursAgo: Double? }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func group(_ s: S) -> SessionGroup {
        .of(needsYou: s.needs, working: s.working, lastActive: s.hoursAgo.map { now.addingTimeInterval(-$0 * 3600) }, now: now)
    }

    func testSectionsInOrderKeepingManualOrder() {
        let list = [S(id: 1, needs: false, working: false, hoursAgo: 30), S(id: 2, needs: false, working: true, hoursAgo: 30),
                    S(id: 3, needs: false, working: false, hoursAgo: 2), S(id: 4, needs: true, working: true, hoursAgo: nil),
                    S(id: 5, needs: false, working: false, hoursAgo: 23.9), S(id: 6, needs: false, working: false, hoursAgo: nil)]
        let s = SessionGroup.sections(list, id: \.id, group: group)
        XCTAssertEqual(s.map(\.group), [.needsYou, .working, .active, .dormant])
        XCTAssertEqual(s.map { $0.items.map(\.id) }, [[4], [2], [3, 5], [1, 6]])
        // the pointer is over the list: 3 stays under dormant where it was; 5, new since, is placed live
        let held = SessionGroup.sections(list, id: \.id, held: [3: .dormant, 4: .needsYou], group: group)
        XCTAssertEqual(held.map { $0.items.map(\.id) }, [[4], [2], [5], [1, 3, 6]])
        XCTAssertTrue(SessionGroup.sections([S](), id: \.id, group: group).isEmpty)
    }

    func testFoldAndOrderPacking() {
        XCTAssertEqual(SessionGroup.folded("dormant"), [.dormant])
        XCTAssertEqual(SessionGroup.toggled(.dormant, in: "dormant"), "")
        XCTAssertEqual(SessionGroup.toggled(.needsYou, in: "dormant"), "needs you,dormant")
        let at = Date(timeIntervalSince1970: 1_800_000_040)
        let back = SessionGroup.unpack(SessionGroup.pack(order: 17, lastActive: at))
        XCTAssertEqual(back.order, 17)
        XCTAssertEqual(back.lastActive, Date(timeIntervalSince1970: 1_800_000_000)) // to the minute
        XCTAssertEqual(SessionGroup.unpack(12).order, 12); XCTAssertNil(SessionGroup.unpack(12).lastActive) // an older host
        XCTAssertEqual(SessionGroup.unpack(SessionGroup.pack(order: 5000, lastActive: nil)).order, 999)
    }

    func testLastMessageIgnoresWhatReopeningAppends() {
        let tail = """
        {"type":"user","timestamp":"2026-12-20T10:00:00.000Z","message":{}}
        {"type":"assistant","timestamp":"2026-12-20T10:05:30.250Z","message":{}}
        {"type":"queue-operation","timestamp":"2026-12-24T00:50:00.000Z"}
        {"type":"bridge-session","sessionId":"x"}
        """
        XCTAssertEqual(SessionGroup.lastMessage(inTail: tail), Date(timeIntervalSince1970: 1_797_761_130.25))
        XCTAssertNil(SessionGroup.lastMessage(inTail: "{\"type\":\"bridge-session\"}"))
    }
}
