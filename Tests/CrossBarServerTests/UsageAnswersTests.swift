import CrossBarUsage
import Foundation
import XCTest
@testable import CrossBarServer

private let mini = "9c2f6f0e-1111-4c55-8a7b-0d5c1c1f2a11"
private let work = "claude:0123456789abcdef"

/// A part as a Mac tells it, with all its tokens in the cache.
private func part(_ at: String, _ harness: String, _ model: String, _ tokens: Int, _ cost: Double, _ session: String = "") -> String {
    #"[\#(t(at)),"\#(harness)","\#(model)","\#(session)",1,0,0,\#(tokens),0,\#(cost),1,\#(tokens)]"#
}

extension TestServer {
    /// Stores what a Mac used, by the UTC days it was used on.
    fileprivate func use(on mac: String = TestServer.mac, _ parts: [String]) throws {
        let days = Dictionary(grouping: parts) { Clock.utcDay(json($0)[0] as? Int ?? 0) }
        for (day, parts) in days {
            try state.database.write(.usage, mac: mac, day: day, parts: "[\(parts.joined(separator: ","))]")
        }
    }

    fileprivate func know(_ mac: String) throws {
        try state.database.add(
            Device(id: Secret.uuid(), name: "Mac", mac: mac, createdAt: now, lastSeenAt: now), tokenHash: Secret.hash(mac))
        try state.knowMacs()
    }
}

/// The buckets with any use, as `start-end name tokens cost`.
private func used(_ answer: NSObject) -> [String] {
    (answer["buckets"] as? [NSObject] ?? []).flatMap { bucket in
        (bucket["models"] as? [NSObject] ?? []).map {
            "\(bucket["start"].text.dropFirst(5).prefix(11))-\(bucket["end"].text.dropFirst(11).prefix(5)) \($0["name"].text) \($0["tokens"]) \($0["cost"])"
        }
    }
}

final class UsageAnswersTests: XCTestCase {
    private func ask(_ server: TestServer, _ query: String, zone: String = "UTC") -> NSObject {
        let got = server.get("/api/v1/usage?timezone=\(zone)&\(query)", server.pair(canChange: false))
        XCTAssertEqual(got.status, 200, query)
        return got.body
    }

    private func starts(_ answer: NSObject) -> [String] { (answer["buckets"] as? [NSObject] ?? []).map { $0["start"].text } }

    func testAPhoneAsksForAPeriodOrADay() throws {
        let server = try TestServer()
        XCTAssertEqual(server.get("/api/v1/usage?timezone=UTC&period=24h", "").refusal, "401 not_paired")
        let cookie = server.pair(canChange: false)
        for query in ["period=24h", "period=7d", "period=7d&bucket=hour", "period=30d", "day=2026-12-27", "day=1970-01-01", "day=9999-12-31"] {
            XCTAssertEqual(server.get("/api/v1/usage?timezone=UTC&\(query)", cookie).status, 200, query)
        }
        for query in [
            "timezone=UTC", "timezone=UTC&period=7d&day=2026-12-27", "timezone=UTC&period=1d", "timezone=UTC&period=", "period=7d",
            "timezone=UTC&day=", "timezone=UTC&day=2026-02-29", "timezone=UTC&day=2026-12-27T00:00:00Z", "timezone=UTC&day=27", "day=2026-12-27",
            "timezone=UTC&period=30d&bucket=hour", "timezone=UTC&period=7d&bucket=day", "timezone=UTC&day=2026-12-27&bucket=hour"
        ] {
            XCTAssertEqual(server.get("/api/v1/usage?\(query)", cookie).refusal, "400 bad_request", query)
        }
        XCTAssertEqual(server.write("POST", "/api/v1/usage?timezone=UTC&period=7d", cookie, "").refusal, "405 method_not_allowed")
    }

    func testThePeriodsEndWithNow() throws {
        // It is 12:00:01 in Seoul.
        let server = try TestServer()
        let hours = ask(server, "period=24h", zone: "Asia/Seoul")
        XCTAssertEqual(hours["bucket"].text, "hour")
        XCTAssertEqual(starts(hours).count, 24)
        XCTAssertEqual(starts(hours).first, "2026-12-26T13:00:00+09:00")
        XCTAssertEqual(hours["buckets"][23], json(#"{"start":"2026-12-27T12:00:00+09:00","end":"2026-12-27T13:00:00+09:00","models":[]}"#))
        XCTAssertEqual(hours["models"], json("[]"))
        XCTAssertEqual(hours["tools"], json("[]"))
        let week = ask(server, "period=7d&bucket=hour", zone: "Asia/Seoul")
        XCTAssertEqual(week["bucket"].text, "hour")
        XCTAssertEqual(starts(week).count, 168)
        XCTAssertEqual(starts(week).first, "2026-12-20T13:00:00+09:00")
        for (period, count, first) in [("7d", 7, "2026-12-21"), ("30d", 30, "2026-11-28")] {
            let days = ask(server, "period=\(period)", zone: "Asia/Seoul")
            XCTAssertEqual(days["bucket"].text, "day")
            XCTAssertEqual(starts(days).count, count)
            XCTAssertEqual(starts(days).first, "\(first)T00:00:00+09:00")
            XCTAssertEqual(days["buckets"][count - 1]["end"].text, "2026-12-28T00:00:00+09:00")
        }
    }

    func testADayHasEveryClockHour() throws {
        let server = try TestServer()
        let today = ask(server, "day=2026-12-27", zone: "Asia/Kolkata")
        XCTAssertEqual(today["bucket"].text, "hour")
        XCTAssertEqual(starts(today).count, 24)
        XCTAssertEqual(starts(today).last, "2026-12-27T23:00:00+05:30")
        let spring = starts(ask(server, "day=2026-03-08", zone: "America/New_York"))
        XCTAssertEqual(spring.count, 23)
        XCTAssertEqual(spring[1...2], ["2026-03-08T01:00:00-05:00", "2026-03-08T03:00:00-04:00"])
        let autumn = starts(ask(server, "day=2026-11-01", zone: "America/New_York"))
        XCTAssertEqual(autumn.count, 25)
        XCTAssertEqual(autumn[1...2], ["2026-11-01T01:00:00-04:00", "2026-11-01T01:00:00-05:00"])
        XCTAssertEqual(autumn.last, "2026-11-01T23:00:00-05:00")
        // Samoa skipped this one.
        XCTAssertEqual(starts(ask(server, "day=2011-12-30", zone: "Pacific/Apia")), [])
    }

    func testUseGoesIntoTheLocalHourOrDay() throws {
        let server = try TestServer()
        try server.use([
            part("2026-12-25T18:15Z", "claude", "claude-opus-5-5", 1, 1), part("2026-12-25T18:30Z", "claude", "claude-opus-5-5", 2, 2),
            part("2026-12-26T18:15Z", "codex", "gpt-6-sol", 4, 0.5), part("2026-12-27T03:00Z", "claude", "claude-opus-5-5", 8, 4),
            part("2026-12-27T18:30Z", "claude", "claude-opus-5-5", 16, 8)
        ])
        // Midnight is 18:30 UTC.
        XCTAssertEqual(used(ask(server, "day=2026-12-26", zone: "Asia/Kolkata")), [
            "12-26T00:00-01:00 Opus 5.5 2 2", "12-26T23:00-00:00 GPT-6 Sol 4 0.5"
        ])
        let days = ask(server, "period=7d", zone: "Asia/Kolkata")
        XCTAssertEqual(used(days), [
            "12-25T00:00-00:00 Opus 5.5 1 1", "12-26T00:00-00:00 GPT-6 Sol 4 0.5", "12-26T00:00-00:00 Opus 5.5 2 2",
            "12-27T00:00-00:00 Opus 5.5 8 4"
        ])
        XCTAssertEqual(days["models"], json("""
        [{"name":"GPT-6 Sol","color":"oklch(0.49 0.18 261)","tokens":4,"cost":0.5},
         {"name":"Opus 5.5","color":"oklch(0.52 0.22 306)","tokens":11,"cost":7}]
        """))
        XCTAssertEqual(days["tools"], json("""
        [{"id":"claude","name":"Claude Code","tokens":11,"cost":7},{"id":"codex","name":"Codex","tokens":4,"cost":0.5}]
        """))
    }

    func testModelsOfOneNameAreOne() throws {
        let server = try TestServer()
        try server.use([
            part("2026-12-27T01:00Z", "claude", "claude-opus-5-5", 1, 1), part("2026-12-27T01:00Z", "claude", "claude-opus-5-5-20261101", 2, 1),
            part("2026-12-27T01:00Z", "copilot", "copilot/claude-opus-5.5", 4, 1), part("2026-12-27T01:00Z", "claude", "claude-opus-5", 8, 1),
            part("2026-12-27T01:00Z", "codex", "codex-auto-review", 16, 1),
            // Of a family the app doesn't know.
            part("2026-12-27T01:00Z", "copilot", "copilot/O3", 32, 1), part("2026-12-27T01:00Z", "copilot", "o3", 64, 1)
        ])
        let answer = ask(server, "period=24h")
        XCTAssertEqual(used(answer), ["12-27T01:00-02:00 Opus 5 8 1", "12-27T01:00-02:00 Opus 5.5 7 3", "12-27T01:00-02:00 o3 96 2"])
        XCTAssertEqual((answer["models"] as? [NSObject])?.prefix(2).map { $0["color"].text }, ["oklch(0.6 0.198 306)", "oklch(0.52 0.22 306)"])
        XCTAssertEqual((answer["tools"] as? [NSObject])?.map { $0["id"].text }, ["claude", "copilot"], "the app doesn't show automatic reviews")
    }

    func testUseOfSeveralMacsCountsOnce() throws {
        let server = try TestServer()
        try server.know(mini)
        func opus(_ tokens: Int, _ cost: Double, _ session: String) -> String {
            part("2026-12-27T01:00Z", "claude", "claude-opus-5-5", tokens, cost, session)
        }
        try server.use([opus(10, 1, "claude:a"), opus(100, 1, "claude:b"), opus(1000, 1, "")])
        try server.use(on: mini, [opus(30, 4, "claude:a"), opus(100, 9, "claude:b"), opus(1000, 1, "")])
        try server.use(on: "gone", [opus(1_000_000, 1, "claude:c")])
        XCTAssertEqual(used(ask(server, "period=24h")), ["12-27T01:00-02:00 Opus 5.5 2130 7"])
        // A day that was read before is read again once it changes.
        try server.use([opus(50, 5, "claude:a")])
        XCTAssertEqual(used(ask(server, "period=24h")), ["12-27T01:00-02:00 Opus 5.5 1150 15"])
        try server.state.database.removeDevice(XCTUnwrap(server.state.others[mini]?.device))
        try server.state.knowMacs()
        XCTAssertNil(server.state.database.readUsage[mini])
        XCTAssertEqual(used(ask(server, "period=24h")), ["12-27T01:00-02:00 Opus 5.5 50 5"])
    }

    func testAbsurdUsageEndsNothing() throws {
        let server = try TestServer(empty: true)
        let most = 10_000_000_000
        let good = part("2026-12-27T01:00Z", "claude", "claude-opus-5-5", most, 1e308)
        let bad = [
            #"[1798333200,"claude","m","",1,0,0,9223372036854775807,0,1,1,1]"#, #"[1798333200,"new","m","",1,0,0,1,0,1,1,1]"#,
            #"[-9223372036854775808,"claude","m","",1,0,0,1,0,1,1,1]"#, "null", "{}", "[]"
        ]
        try server.use([good, good, good] + bad)
        for (day, text) in ["", "{}", "[1", String(repeating: "[", count: 100_000)].enumerated() {
            try server.state.database.write(.usage, mac: TestServer.mac, day: Clock.utcDay(server.now) - 1 - day, parts: text)
        }
        let answer = ask(server, "period=30d")
        XCTAssertEqual(answer["tools"][0]["tokens"], (3 * most) as NSNumber)
        XCTAssertEqual(answer["tools"][0]["cost"], 1e308 as NSNumber)
        var sum = UsageSum(tokens: Int.max - 1, cost: 1)
        sum.add(UsageSum(tokens: 2, cost: .infinity))
        XCTAssertEqual(sum, UsageSum(tokens: Int.max, cost: 1))
        let zone = try XCTUnwrap(Clock.zone("Asia/Seoul"))
        for now in [Int.min, 0, Int.max] {
            for span in [UsageSpan.hours(24), .days(30), .day(0)] { _ = try server.state.usage(span, now: now, zone: zone) }
        }
    }
}

final class HistoryUsageTests: XCTestCase {
    private func read(_ server: TestServer, _ account: String, _ resource: String, _ window: Int, _ readings: [(String, Double, String)]) throws {
        for (at, used, resets) in readings {
            let sample = Sample(
                fetchedAt: t("2026-12-\(at)Z"), used: used, limit: 100, resetsAt: t("2026-12-\(resets)Z"), windowSeconds: window)
            try server.state.database.store(account: account, resource: resource, mac: "m", sample, onConflict: .update)
        }
    }

    private func ask(_ server: TestServer, _ account: String, _ resource: String, _ more: String = "&usage=true") -> NSObject {
        let path = "/api/v1/limits/history?timezone=UTC&account_id=\(account)&resource=\(resource)\(more)"
        let got = server.get(path, server.pair(canChange: false))
        XCTAssertEqual(got.status, 200)
        return got.body
    }

    private func amounts(_ list: NSObject) -> [String] {
        (list as? [NSObject] ?? []).filter { $0["percent"] is NSNumber }.map { item in
            guard item["usage"] is NSDictionary else { return "\(item["percent"]) -" }
            return "\(item["percent"]) \(item["usage"]["tokens"]) \(item["usage"]["cost"])"
        }
    }

    func testUsageClimbsWithinAWindowAndFallsAtAReset() throws {
        let server = try TestServer(empty: true)
        try read(server, work, "session", 18_000, [
            ("26T09:20", 10, "26T14:07"), ("26T09:50", 20, "26T14:07"), ("26T11:40", 40, "26T14:07"), ("26T14:40", 0, "26T19:40"),
            ("26T15:10", 5, "26T20:07")
        ])
        try server.use([
            // The first one is before the window.
            part("2026-12-26T08:45Z", "claude", "claude-opus-5-5", 1, 1), part("2026-12-26T09:00Z", "claude", "claude-opus-5-5", 10, 1),
            part("2026-12-26T09:45Z", "claude", "claude-haiku-5-5", 100, 1), part("2026-12-26T10:00Z", "codex", "gpt-6-sol", 5, 1),
            part("2026-12-26T11:30Z", "claude", "claude-opus-5-5", 1000, 1), part("2026-12-26T11:45Z", "claude", "claude-opus-5-5", 10_000, 1),
            // Between the windows.
            part("2026-12-26T14:30Z", "claude", "claude-opus-5-5", 3, 1),
            part("2026-12-26T15:00Z", "claude", "claude-opus-5-5", 7, 1), part("2026-12-26T15:15Z", "claude", "claude-opus-5-5", 9, 1)
        ])
        let history = ask(server, work, "session")
        XCTAssertEqual(history["usage"].text, "included")
        // The reading of 0% is from before its window started, because an idle window slides.
        XCTAssertEqual(amounts(history["slots"]), ["20 110 2", "40 1110 3", "0 0 0", "5 7 1"])
        XCTAssertEqual(amounts(history["windows"]), ["40 1110 3", "5 7 1"])
        XCTAssertNil(try XCTUnwrap((history["slots"] as? [[String: Any]])?.first)["usage"], "nothing was read then")

        let without = ask(server, work, "session", "")
        XCTAssertEqual(without["usage"].text, "available")
        XCTAssertEqual(amounts(without["slots"]), ["20 -", "40 -", "0 -", "5 -"])
        XCTAssertEqual(ask(server, work, "session", "&usage=1")["usage"].text, "available")
    }

    func testAWindowWithoutAKnownStartHasNoUsage() throws {
        let server = try TestServer(empty: true)
        let sample = Sample(fetchedAt: t("2026-12-26T09:20Z"), used: 10, limit: 100, windowSeconds: 18_000)
        try server.state.database.store(account: work, resource: "session", mac: "m", sample, onConflict: .update)
        let history = ask(server, work, "session")
        XCTAssertEqual(history["usage"].text, "included")
        XCTAssertEqual(amounts(history["windows"]), ["10 -"])
        XCTAssertEqual(amounts(history["slots"]), ["10 -"])
    }

    func testAResetAMomentBeforeTheHourTakesNothingFromTheWindowBefore() throws {
        for resets in ["14:59:59.900", "15:00:00", "15:00:07"] {
            let server = try TestServer(empty: true)
            let sample = Sample(
                fetchedAt: t("2026-12-26T10:20Z"), used: 1, limit: 100, resetsAt: Clock.parse("2026-12-26T\(resets)Z"), windowSeconds: 18_000)
            try server.state.database.store(account: work, resource: "session", mac: "m", sample, onConflict: .update)
            try server.use([
                part("2026-12-26T09:45Z", "claude", "claude-opus-5-5", 1000, 1), part("2026-12-26T10:00Z", "claude", "claude-opus-5-5", 10, 1)
            ])
            XCTAssertEqual(amounts(ask(server, work, "session")["windows"]), ["1 10 1"], resets)
        }
    }

    func testAnIdleWindowWithoutAResetTimeHasNoUsageOfTheOneBefore() throws {
        let server = try TestServer(empty: true)
        try read(server, work, "session", 18_000, [("26T09:50", 60, "26T10:30")])
        let idle = Sample(fetchedAt: t("2026-12-26T10:35Z"), used: 0, limit: 100, windowSeconds: 18_000)
        try server.state.database.store(account: work, resource: "session", mac: "m", idle, onConflict: .update)
        try server.use([
            part("2026-12-26T09:45Z", "claude", "claude-opus-5-5", 1000, 1), part("2026-12-26T10:15Z", "claude", "claude-opus-5-5", 5000, 1)
        ])
        let history = ask(server, work, "session")
        XCTAssertEqual(amounts(history["windows"]), ["60 1000 1", "0 -"])
        XCTAssertEqual(amounts(history["slots"]), ["60 1000 1", "0 -"])
    }

    func testAnAccountReadOnlyBeforeTheChartStillCounts() throws {
        let server = try TestServer(empty: true)
        // The chart starts on 11-30, and its first window on 11-25.
        let weekly = 604_800
        let reading = Sample(fetchedAt: t("2026-11-30T11:00Z"), used: 1, limit: 100, resetsAt: t("2026-12-02T00:00Z"), windowSeconds: weekly)
        try server.state.database.store(account: work, resource: "weekly", mac: "m", reading, onConflict: .update)
        XCTAssertEqual(ask(server, work, "weekly")["usage"].text, "included")
        let other = Sample(fetchedAt: t("2026-11-27T00:00Z"), used: 50, limit: 100, resetsAt: t("2026-12-01T00:00Z"), windowSeconds: weekly)
        try server.state.database.store(account: "claude:other", resource: "weekly", mac: "m", other, onConflict: .update)
        XCTAssertEqual(ask(server, work, "weekly")["usage"].text, "unsupported")
    }

    func testSeveralAccountsCanNotBeToldApart() throws {
        let server = try TestServer(empty: true)
        let weekly = 604_800
        try read(server, work, "weekly", weekly, [("26T09:20", 10, "30T00:00")])
        try read(server, "codex:a", "weekly", weekly, [("26T09:20", 10, "30T00:00")])
        // Long ago, so that its use isn't in what is shown.
        try read(server, "claude:old", "session", 18_000, [("26T09:20", 10, "26T14:00")])
        try server.state.database.connection.run("UPDATE sample SET fetched_at = fetched_at - 2592000 WHERE series = 3")
        XCTAssertEqual(ask(server, work, "weekly")["usage"].text, "included")

        try read(server, "claude:other", "session", 18_000, [("20T09:20", 10, "20T14:00")])
        XCTAssertEqual(ask(server, work, "weekly")["usage"].text, "unsupported")
        XCTAssertEqual(ask(server, "codex:a", "weekly")["usage"].text, "included")
        // It is reported now, though it has no reading yet.
        server.tell(#"{"type":"limits","accounts":[{"key":"codex:b","provider":"codex","provider_name":"Codex","name":"B","resources":{}}]}"#)
        XCTAssertEqual(ask(server, "codex:a", "weekly")["usage"].text, "unsupported")
        XCTAssertEqual(ask(server, "codex:a", "weekly", "")["usage"].text, "unsupported")
    }

    func testALimitThatIsNotInTheTableHasNoUsage() throws {
        let server = try TestServer(empty: true)
        for (account, resource) in [("codex:a", "spark"), ("codex:a", "sparkWeekly"), ("cursor:a", "session"), (work, "opusWeekly")] {
            try read(server, account, resource, 18_000, [("26T09:20", 10, "26T14:00")])
            XCTAssertEqual(ask(server, account, resource)["usage"].text, "unsupported", "\(account) \(resource)")
        }
        let sample = Sample(fetchedAt: t("2026-12-26T09:20Z"), used: 10, limit: 100, resetsAt: t("2026-12-26T14:00Z"))
        try server.state.database.store(account: work, resource: "session", mac: "m", sample, onConflict: .update)
        XCTAssertEqual(ask(server, work, "session")["usage"].text, "unsupported", "the length of its window isn't known")
    }

    func testSomeLimitsCountOnlySomeModels() throws {
        let server = try TestServer(empty: true)
        let models = [
            ("claude", "claude-sonnet-5-5"), ("claude", "claude-fable-5-2"), ("claude", "claude-opus-5-5"), ("antigravity", "gemini-3.8-flash"),
            ("antigravity", "Gemini 4 Argon tiered high"), ("antigravity", "claude-sonnet-5-5"), ("codex", "gpt-6-sol")
        ]
        try server.use(models.enumerated().map { part("2026-12-26T09:00Z", $1.0, $1.1, 1 << $0, 1) })
        for (account, resource, tokens) in [
            (work, "session", 7), (work, "weekly", 7), (work, "sonnet", 1), (work, "fable", 2), ("codex:a", "session", 64), ("codex:a", "weekly", 64),
            ("antigravity:a", "geminiSession", 24), ("antigravity:a", "geminiWeekly", 24), ("antigravity:a", "argonWeekly", 16),
            ("antigravity:a", "nonGeminiSession", 32), ("antigravity:a", "nonGeminiWeekly", 32)
        ] {
            try read(server, account, resource, 604_800, [("26T09:20", 10, "30T00:00")])
            XCTAssertEqual(ask(server, account, resource)["windows"][0]["usage"]["tokens"], tokens as NSNumber, "\(account) \(resource)")
        }
    }

    func testAbsurdReadingsEndNothing() throws {
        let server = try TestServer(empty: true)
        let utc = try XCTUnwrap(Clock.zone("UTC"))
        for (at, resets, window) in [(0, Int.max, 18_000), (Int.max, Int.min, Int.max), (Int.min, Int.min, Int.max), (server.now, Int.min, 18_000)] {
            let sample = Sample(fetchedAt: at, used: 2, limit: 100, resetsAt: resets, windowSeconds: window)
            try server.state.database.store(account: work, resource: "session", mac: "m", sample, onConflict: .update)
        }
        for now in [Int.min, 0, server.now, Int.max] {
            _ = try server.state.history(account: work, resource: "session", withUsage: true, now: now, zone: utc)
        }
    }
}
