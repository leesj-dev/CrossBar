@testable import CrossBarKit
import CrossBarSwitch
import XCTest
@testable import CrossBarCLI

final class SwitchCommandTests: XCTestCase {
    private let links = [
        SignInLink(accountID: "claude@aaaa1111", kind: .claude, identity: "acct-a/org-a"),
        SignInLink(accountID: "claude@bbbb2222", kind: .claude, identity: "acct-b/org-b"),
        SignInLink(accountID: "claude@cccc3333", kind: .claude, identity: "acct-c/org-c"),
        SignInLink(accountID: "codex@dddd4444", kind: .codex, identity: nil)
    ]

    private func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func entry(_ root: [String: Any], _ id: String) -> [String: Any]? {
        (root["accounts"] as? [String: Any])?[id] as? [String: Any]
    }

    func testParsesSwitchArguments() throws {
        XCTAssertEqual(try CLIArguments.parse(["switch"]), CLIArguments(switchSignIn: true))
        XCTAssertEqual(
            try CLIArguments.parse(["switch", "Claude@AAAA1111"]),
            CLIArguments(providerID: "claude@aaaa1111", switchSignIn: true))
        XCTAssertThrowsError(try CLIArguments.parse(["switch", "claude"]))
        XCTAssertThrowsError(try CLIArguments.parse(["switch", "claude@a", "codex@b"]))
    }

    func testListsActiveAndSwitchableAccounts() async throws {
        let engine = SwitchCommand.Engine(
            status: { app in
                app == .claude
                    ? SignInStatus(current: "acct-a/org-a", saved: ["acct-a/org-a", "acct-b/org-b"])
                    : SignInStatus(current: nil, saved: [], problem: "Codex is signed in with an API key.")
            },
            switchTo: { _, _ in XCTFail("nothing to switch"); return .switched })

        let output = await SwitchCommand.run(target: nil, links: links, engine: engine)

        XCTAssertEqual(output.code, 0)
        let root = try json(output.data)
        XCTAssertEqual(root["schema"] as? String, "crossbar.switch.v1")
        XCTAssertEqual(entry(root, "claude@aaaa1111")?["active"] as? Bool, true)
        XCTAssertEqual(entry(root, "claude@aaaa1111")?["switchable"] as? Bool, false)
        XCTAssertEqual(entry(root, "claude@bbbb2222")?["switchable"] as? Bool, true)
        XCTAssertEqual(entry(root, "claude@cccc3333")?["switchable"] as? Bool, false, "nothing saved for C")
        XCTAssertEqual(entry(root, "codex@dddd4444")?["app"] as? String, "codex")
        XCTAssertEqual((root["problems"] as? [String: String])?["codex"], "Codex is signed in with an API key.")
    }

    func testSwitchesThenPrintsTheNewState() async throws {
        nonisolated(unsafe) var current = "acct-a/org-a"
        nonisolated(unsafe) var requested: (SignInKind, String)?
        let engine = SwitchCommand.Engine(
            status: { _ in SignInStatus(current: current, saved: ["acct-a/org-a", "acct-b/org-b"]) },
            switchTo: { app, identity in
                requested = (app, identity)
                current = identity
                return .switched
            })

        let output = await SwitchCommand.run(target: "claude@bbbb2222", links: links, engine: engine)

        XCTAssertEqual(output.code, 0)
        XCTAssertEqual(requested?.0, .claude)
        XCTAssertEqual(requested?.1, "acct-b/org-b")
        let root = try json(output.data)
        XCTAssertEqual(entry(root, "claude@bbbb2222")?["active"] as? Bool, true)
        XCTAssertEqual((root["switched"] as? [String: String])?["outcome"], "switched")
    }

    func testReportsAFailedSwitchAndStillPrints() async throws {
        let engine = SwitchCommand.Engine(
            status: { _ in SignInStatus(current: "acct-a/org-a", saved: ["acct-a/org-a", "acct-b/org-b"]) },
            switchTo: { _, _ in throw SwitchError("Another switch is running on this Mac.") })

        let output = await SwitchCommand.run(target: "claude@bbbb2222", links: links, engine: engine)

        XCTAssertEqual(output.code, SwitchCommand.switchFailed)
        XCTAssertEqual(output.message, "Another switch is running on this Mac.")
        XCTAssertEqual(entry(try json(output.data), "claude@aaaa1111")?["active"] as? Bool, true)
    }

    func testRefusesUnknownAndUnreadAccounts() async throws {
        let engine = SwitchCommand.Engine(
            status: { _ in SignInStatus(current: nil, saved: []) },
            switchTo: { _, _ in XCTFail("must not switch"); return .switched })

        let unknown = await SwitchCommand.run(target: "claude@ffff0000", links: links, engine: engine)
        XCTAssertEqual(unknown.code, 2)
        XCTAssertTrue(unknown.data.isEmpty)

        let unread = await SwitchCommand.run(target: "codex@dddd4444", links: links, engine: engine)
        XCTAssertEqual(unread.code, SwitchCommand.switchFailed)
        XCTAssertNotNil(unread.message)
    }
}
