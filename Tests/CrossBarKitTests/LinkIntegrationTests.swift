import CrossBarSeats
import XCTest
@testable import CrossBarKit
@testable import CrossBarLink

/// The app's side with the real `crossbar-server`, whose path `CROSSBAR_SERVER` gives. The accounts and the apps
/// are made up, the data folder is temporary, and nothing is published.
@MainActor
final class LinkIntegrationTests: XCTestCase {
    private struct Answer {
        let status: Int
        let body: [String: Any]
    }

    private var session = URLSession.shared
    private var base = URL(fileURLWithPath: "/")

    private func send(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> Answer {
        var request = URLRequest(url: try XCTUnwrap(URL(string: path, relativeTo: base)))
        request.httpMethod = method
        if method != "GET" { request.setValue(base.absoluteString, forHTTPHeaderField: "Origin") }
        request.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let (data, response) = try await session.data(for: request)
        return Answer(
            status: (response as? HTTPURLResponse)?.statusCode ?? 0,
            body: (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    /// Asks again until the answer is the one a phone waits for.
    private func poll(_ path: String, until isDone: ([String: Any]) -> Bool) async throws -> [String: Any] {
        for _ in 0..<200 {
            let answer = try await send("GET", path)
            if answer.status == 200, isDone(answer.body) { return answer.body }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("\(path) never got there")
        return [:]
    }

    private func change(_ app: String, to account: AccountKey, on mac: String, confirmed: Int? = nil) async throws -> [String: Any] {
        let id = UUID().uuidString.lowercased()
        var body: [String: Any] = ["mac": mac, "app": app, "account_id": account.rawValue]
        body["confirmed_sessions"] = confirmed
        let asked = try await send("PUT", "/api/v1/changes/\(id)", body)
        XCTAssertEqual(asked.status, 202, "\(asked.body)")
        return try await poll("/api/v1/changes/\(id)") { !["waiting", "running"].contains($0["state"] as? String) }
    }

    func testAPhoneReadsLimitsAndChangesAnAccount() async throws {
        guard let path = ProcessInfo.processInfo.environment["CROSSBAR_SERVER"] else {
            throw XCTSkip("CROSSBAR_SERVER names no server")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LinkIntegrationTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let program = ServerProgram(locate: { URL(fileURLWithPath: path) }, dataFolder: folder)
        let tailscale = FakeTailscale()

        let work = AccountsFixture.Entry(kind: .claude, label: "Work", plan: "Max 5x", used: (42, 31), windows: (18_000, 604_800))
        let home = AccountsFixture.Entry(kind: .claude, label: "Personal", used: (5, 12))
        let app = FakeSeat(.claudeApp, current: work.key, saved: [work.key, home.key])
        app.set { $0.runningSessions = 2 }
        let code = FakeSeat(.claudeCode, current: work.key, saved: [work.key, home.key])
        let fixture = try await AccountsFixture.make([work, home], seats: [app, code], link: { defaults in
            LinkStore(
                defaults: defaults, server: LinkServer(program: program, log: { _ in }),
                publisher: PhonePublisher(commands: tailscale))
        }, in: self)
        let link = fixture.container.link
        addTeardownBlock { @MainActor in link.stop() }
        link.servesPhone = true
        link.start(macID: fixture.container.accountKeys.macID)
        try await waitUntil(timeout: .seconds(10)) { if case .working = link.address { true } else { false } }
        XCTAssertNil(link.problem)
        XCTAssertNil(link.historySince, "nothing was recorded before")

        // Pairing
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = ["User-Agent": "Test (iPhone)"]
        session = URLSession(configuration: configuration)
        base = try XCTUnwrap(tailscale.target.flatMap(URL.init(string:)))
        let page = try await session.data(from: base)
        XCTAssertEqual((page.1 as? HTTPURLResponse)?.statusCode, 200)
        let stranger = try await send("GET", "/api/v1/apps")
        XCTAssertEqual(stranger.status, 401)
        link.isAddingPhone = true
        link.createCode(canChange: false)
        try await waitUntil { link.code != nil }
        let paired = try await send("POST", "/api/v1/pair", ["code": try XCTUnwrap(link.code).code])
        XCTAssertEqual(paired.status, 200, "\(paired.body)")
        try await waitUntil { link.devices.count == 1 && link.ended == .used }
        XCTAssertEqual(link.devices[0].name, "iPhone")
        XCTAssertFalse(link.isAddingPhone)

        // Limits
        let limits = try await poll("/api/v1/limits?timezone=Asia/Seoul") { ($0["accounts"] as? [Any])?.count == 2 }
        let accounts = try XCTUnwrap(limits["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts.map { $0["display_name"] as? String }, ["Work", "Personal"])
        XCTAssertEqual(accounts[0]["account_id"] as? String, work.key.rawValue)
        XCTAssertEqual(accounts[0]["stale"] as? Bool, false)
        let resources = try XCTUnwrap(accounts[0]["resources"] as? [String: [String: Any]])
        XCTAssertEqual(resources["session"]?["used"] as? Double, 42)
        XCTAssertEqual(resources["weekly"]?["windowSeconds"] as? Int, 604_800)
        let history = try await send("GET", "/api/v1/limits/history?account_id=\(work.key.rawValue)&resource=weekly&timezone=Asia/Seoul")
        XCTAssertEqual((history.body["windows"] as? [[String: Any]])?.last?["percent"] as? Double, 31)
        let refresh = try await send("POST", "/api/v1/limits/refresh?timezone=Asia/Seoul")
        XCTAssertEqual(refresh.status, 202)
        XCTAssertEqual(refresh.body["refreshing"] as? Bool, true)
        _ = try await poll("/api/v1/limits?timezone=Asia/Seoul") { $0["refreshing"] as? Bool == false }

        // Changing
        let mac = fixture.container.accountKeys.macID.uuidString.lowercased()
        let refused = try await send("PUT", "/api/v1/changes/\(UUID().uuidString.lowercased())", ["mac": mac])
        XCTAssertEqual(refused.body["code"] as? String, "view_only")
        link.setCanChange(true, link.devices[0])
        try await waitUntil { link.devices.first?.canChange == true }
        let apps = try await poll("/api/v1/apps") { !(($0["macs"] as? [Any]) ?? []).isEmpty }
        XCTAssertEqual((apps["macs"] as? [[String: Any]])?.first?["id"] as? String, mac)

        let done = try await change("claudeCode", to: home.key, on: mac)
        XCTAssertEqual(done["state"] as? String, "done", "\(done)")
        XCTAssertEqual(code.now.changes, [home.key])
        let asks = try await change("claudeApp", to: home.key, on: mac)
        XCTAssertEqual(asks["state"] as? String, "needs_confirmation", "\(asks)")
        XCTAssertEqual(asks["sessions"] as? Int, 2)
        XCTAssertEqual(asks["message"] as? String, "Claude will quit and reopen. 2 Code sessions in it will stop.")
        XCTAssertEqual(app.now.changes, [])
        let confirmed = try await change("claudeApp", to: home.key, on: mac, confirmed: 2)
        XCTAssertEqual(confirmed["state"] as? String, "done", "\(confirmed)")
        XCTAssertEqual(app.now.changes, [home.key])

        // Removing the phone, and the end
        link.remove(link.devices[0])
        try await waitUntil { link.devices.isEmpty }
        let removed = try await send("GET", "/api/v1/apps")
        XCTAssertEqual(removed.status, 401)
        link.recordsHistory = true
        link.servesPhone = false
        try await waitUntil(timeout: .seconds(10)) { link.historySince != nil }
        for _ in 0..<100 {
            guard (try? await session.data(from: base)) != nil else { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("the server still answers")
    }
}
