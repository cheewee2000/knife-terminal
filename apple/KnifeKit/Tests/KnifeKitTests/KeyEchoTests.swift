import XCTest
@testable import KnifeKit

final class KeyEchoTests: XCTestCase {
    func testReadsAsTyped() {
        XCTAssertEqual(KeyEcho.text(["l", "x", "\u{7f}", "s -la", "\r"]), "ls -la⏎")
        XCTAssertEqual(KeyEcho.text(["\u{1b}[A", "\u{1b}", "\u{3}", "\u{7f}"]), "↑esc^C⌫")
        XCTAssertEqual(KeyEcho.text(["\u{1b}[200~a\nb\u{1b}[201~", "\u{1b}[I", "\u{1b}[<0;1;1M"]), "a⏎b") // a paste; focus and mouse reports say nothing
        XCTAssertEqual(KeyEcho.text(["echo hi\r"]), "echo hi⏎")
    }
}
