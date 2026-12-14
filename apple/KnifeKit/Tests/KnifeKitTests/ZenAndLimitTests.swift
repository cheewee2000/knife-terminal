import XCTest
@testable import KnifeKit

final class ZenAndLimitTests: XCTestCase {
    private func m(_ id: String, _ kind: ChatMessage.Kind, detail: String? = nil, ask: Bool = false) -> ChatMessage {
        var q: [AskQuestion]?
        if ask { q = [AskQuestion(["question": "which?", "options": ["a", "b"]])!] }
        return ChatMessage(id: id, kind: kind, text: id, detail: detail, ask: q)
    }

    func testZenKeepsPromptsQuestionsAndFinalReplies() {
        let msgs = [m("u1", .user), m("a1", .assistant), m("t1", .tool), m("a2", .assistant),
                    m("u2", .user), m("a3", .assistant), m("t2", .tool), m("q", .assistant, ask: true),
                    m("a4", .assistant), m("t3", .tool), m("a5", .assistant), m("u3", .user, detail: "queued")]
        // the running turn: its question and the reply before it, not the replies since
        XCTAssertEqual(ChatTranscript.zen(msgs, working: true).map(\.id), ["u1", "a2", "u2", "a3", "q", "u3"])
        // over: its final reply too
        XCTAssertEqual(ChatTranscript.zen(msgs, working: false).map(\.id), ["u1", "a2", "u2", "a3", "q", "u3", "a5"])
    }

    func testEarlierMessagesStay() {
        func m(_ id: String) -> ChatMessage { ChatMessage(id: id, kind: .assistant, text: id) }
        let e = ChatTranscript.earlier
        let known = [e, m("1"), m("2"), m("3"), m("4")]            // the Mac sent a long stretch…
        let tail = [e, m("3"), m("4"), m("5")]                     // …then went back to the tail
        XCTAssertEqual(ChatTranscript.merged(known: known, tail: tail).map(\.id), [e.id, "1", "2", "3", "4", "5"])
        XCTAssertEqual(ChatTranscript.merged(known: [m("3"), m("4")], tail: [m("1"), m("2"), m("3"), m("4")]).map(\.id), ["1", "2", "3", "4"]) // a longer one replaces
        XCTAssertEqual(ChatTranscript.merged(known: known, tail: [m("9")]).map(\.id), ["9"])   // another session: start over
        XCTAssertEqual(ChatTranscript.merged(known: [e, m("3")], tail: [m("3"), m("4")]).map(\.id), ["3", "4"]) // nothing earlier after all
    }

    func testTurnSeconds() {
        let msgs = ChatTranscript.parse(jsonlLines: [
            #"{"type":"user","uuid":"u","timestamp":"2026-12-14T10:00:00.000Z","message":{"role":"user","content":"go"}}"#,
            #"{"type":"assistant","uuid":"a","timestamp":"2026-12-14T10:00:30.250Z","message":{"content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"ls"}}]}}"#,
            #"{"type":"assistant","uuid":"b","timestamp":"2026-12-14T10:04:12.900Z","message":{"content":[{"type":"text","text":"done"}]}}"#,
        ])
        XCTAssertEqual(msgs.map(\.secs), [nil, 30, 252])
    }

    func testResetDate() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        func at(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int = 0) -> Date {
            cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
        }
        let now = at(2026, 12, 13, 21, 30)
        XCTAssertEqual(UsageLimit.resetDate(in: "You've hit your Fable limit · resets 11pm (America/New_York). /model to switch models.", now: now),
                       at(2026, 12, 13, 23))
        // already past today → tomorrow; minutes; another zone (Seoul is 14 h ahead of New York in winter)
        XCTAssertEqual(UsageLimit.resetDate(in: "You've hit your limit · resets 9:15am (America/New_York)", now: now), at(2026, 12, 14, 9, 15))
        XCTAssertEqual(UsageLimit.resetDate(in: "You've hit your Fable limit · resets 1pm (Asia/Seoul).", now: now), at(2026, 12, 13, 23))
        XCTAssertEqual(UsageLimit.resetDate(in: "You've hit your Fable limit · resets Dec 20 at 1pm (America/New_York).", now: now), at(2026, 12, 20, 13))
        XCTAssertEqual(UsageLimit.resetDate(in: "You've hit your limit · resets 12am (America/New_York)", now: now), at(2026, 12, 14, 0))
        XCTAssertNil(UsageLimit.resetDate(in: "API Error: 529 Overloaded.", now: now))
        XCTAssertNil(UsageLimit.resetDate(in: "the cache resets 11pm (America/New_York)", now: now)) // not a limit line
    }
}
