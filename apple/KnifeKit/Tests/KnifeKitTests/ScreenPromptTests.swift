import XCTest
@testable import KnifeKit

final class ScreenPromptTests: XCTestCase {
    let rule = String(repeating: "─", count: 60)

    // as Claude Code 2.1.278 draws a permission prompt
    func testPermissionPrompt() {
        let screen = """
        ❯ Test only: run the bash command: touch probe2.txt — nothing else.
          ⎿  $ touch probe2.txt
        \(rule)
         Bash command
         Tip: auto mode handles these prompts for you — choose "switch to auto mode" below
           touch probe2.txt
           Create empty probe2 file
         Do you want to proceed?
         ❯ 1. Yes
           2. Yes, and don’t ask again for: touch *
           3. Yes, and switch to auto mode · auto mode handles these prompts for you
           4. No
         Esc to cancel · Tab to amend


        """
        let p = ScreenPrompt.parse(screen)
        XCTAssertEqual(p?.title, "Bash command")
        XCTAssertEqual(p?.body.last, "Do you want to proceed?")
        XCTAssertEqual(p?.body.contains("touch probe2.txt"), true)
        XCTAssertEqual(p?.options, ["Yes", "Yes, and don’t ask again for: touch *",
                                    "Yes, and switch to auto mode · auto mode handles these prompts for you", "No"])
    }

    // AskUserQuestion multiSelect as 2.1.278 draws it: unnumbered Submit, "Chat about this" under a rule
    func testMultiSelect() {
        let screen = """
        ←  ☒ Colors  ✔ Submit  →
        Pick colors
        ❯ 1. [ ] Red
                 Red
          2. [✔] Green
                 Green
          3. [ ] Type something
             Submit
        \(rule)
          4. Chat about this

        Enter to select · ↑/↓ to navigate · Esc to cancel
        """
        let p = ScreenPrompt.parse(screen)
        XCTAssertEqual(p?.options.first, "[ ] Red")
        XCTAssertEqual(p?.multiSelect, true)
        XCTAssertEqual(ScreenPrompt.parse("Ready to submit your answers?\n❯ 1. Submit answers\n  2. Cancel\nEsc to cancel")?.multiSelect, false)
        XCTAssertEqual(ScreenPrompt.parse("────────────\nReady to submit your answers?\n❯ 1. Submit answers\n  2. Cancel\n\n")?.options, ["Submit answers", "Cancel"]) // 2.1.308: no footer
    }

    func testIdleScreenHasNoPrompt() {
        let screen = """
        ⏺ Done. 1. first thing  2. second thing
        \(rule)
        ❯ 
        \(rule)
          claude │ proj ░░░░░░░░░░ 6% │ 5h ░░░░░░░░░░ 4% (3h28m)
          ⏸ manual mode on · esc to interrupt
        """
        XCTAssertNil(ScreenPrompt.parse(screen))
    }

    /// Claude Code 2.1.332's folder-trust check: no numbers, the arrow starts on "No".
    func testUnnumberedMenu() {
        let screen = """
          1. a numbered line further up the screen is not this menu's
        okrawl@Okras-Mac-mini Crowsflight-iOS % claude

        ────────────────────────────────────────────────────────────
         Accessing workspace:

         /Users/okrawl/.knife/projects/Crowsflight-iOS

         Quick safety check: Is this a project you created or one you trust?

         Security guide

         ❯ No, exit
           Yes, I trust this folder

         Enter to confirm · Esc to cancel
        """
        let p = ScreenPrompt.parse(screen)
        XCTAssertEqual(p?.options, ["No, exit", "Yes, I trust this folder"])
        XCTAssertEqual(p?.title, "Accessing workspace:")
        XCTAssertEqual(p?.keys(picking: 2), ["\u{1b}[B", "\r"])
        XCTAssertEqual(p?.keys(picking: 1), ["\r"])
        XCTAssertEqual(["2\r", "yes\r", "Y", "no"].map { p?.option(for: $0) }, [2, 2, 2, 1])
        XCTAssertNil(p?.option(for: "\r"))
        XCTAssertNil(p?.option(for: "3"))
        // a numbered menu still takes its digit
        XCTAssertEqual(ScreenPrompt.parse("Proceed?\n❯ 1. Yes\n  2. No\nEsc to cancel")?.keys(picking: 2), ["2"])
        // the ordinary input box is not a menu
        XCTAssertNil(ScreenPrompt.parse("────────────\n❯ fix the bug\n────────────\n  Enter to confirm · Esc to cancel"))
    }
}
