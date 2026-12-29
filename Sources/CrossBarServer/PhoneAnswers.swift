import CrossBarMessages
import Foundation

/// 400 days, the longest that browsers keep a cookie.
private let cookieAge = 34_560_000
private let longestName = 200

extension ServerState {
    /// Answers a request that passed the checks.
    func answer(_ access: Access, _ head: RequestHead, body: Data, now: Int) throws -> Reply {
        if case .file(let path) = access.route {
            guard let file = page[path] else { throw Failure.unknownPath }
            return Self.file(file, head.headers)
        }
        if let from = access.from, try database.saw(from.device, now: now) { try sendDevices() }
        requests.settle(now: now)
        switch access.route {
        case .file:
            throw Failure.unknownPath
        case .mac(.pair):
            return try connectMac(body: body, now: now)
        case .mac(let route):
            guard let from = access.from else { throw Failure.notConnected }
            if !access.route.worksAfterMove, let answer = try movedAnswer() { return answer }
            return try answerMac(route, device: from.device, head, body: body, now: now)
        case .pair:
            return try pair(access, head.headers, body: body, now: now)
        case .limits:
            return try .json(200, limits(zone(of: head), now: now))
        case .refresh:
            let zone = try zone(of: head)
            let isRefreshing = refresh(now: now)
            var reply = try Reply.json(isRefreshing ? 202 : 200, limits(zone, now: now))
            // The same cookie again, so that a phone in use stays connected.
            if let from = access.from { setCookie(&reply, access.address, from.token) }
            return reply
        case .history:
            let zone = try zone(of: head)
            func name(_ field: String) throws -> String {
                guard let value = head.parameter(field), (1...longestName).contains(value.unicodeScalars.count) else {
                    throw Failure.badRequest
                }
                return value
            }
            return try .json(200, history(
                account: name("account_id"), resource: name("resource"), withUsage: head.parameter("usage") == "true", now: now, zone: zone))
        case .burnRate:
            struct Rates: Encodable { var providers: [BurnRate] }
            let plans = Dictionary(
                allAccounts().compactMap { account in account.plan.map { (account.key.rawValue, $0) } },
                uniquingKeysWith: { _, last in last })
            let rates = try database.burnRates(costs: allCosts(), plans: plans, now: now, zone: zone(of: head))
            return try .json(200, Rates(providers: rates))
        case .usage:
            let zone = try zone(of: head)
            let span = UsageSpan(period: head.parameter("period"), day: head.parameter("day"), bucket: head.parameter("bucket"))
            guard let span else { throw Failure.badRequest }
            return try .json(200, usage(span, now: now, zone: zone))
        case .apps:
            return try .json(200, apps(canChange: access.from?.device.canChange == true, now: now))
        case .requestChange(let id):
            return try putChange(id, by: nil, body: body, now: now)
        case .readChange(let id):
            guard let change = requests.change(id) else { throw Failure.notFound }
            return try .json(200, change)
        }
    }

    private func zone(of head: RequestHead) throws -> TimeZone {
        guard let zone = head.parameter("timezone").flatMap(Clock.zone) else { throw Failure.badRequest }
        return zone
    }

    // MARK: Files

    private static func file(_ file: PageFiles.File, _ headers: Headers) -> Reply {
        let isKnown = headers.all("if-none-match").filter(Headers.isText).contains { value in
            value.split(separator: ",").contains { part in
                let tag = part.trimmingCharacters(in: .whitespaces)
                return tag == "*" || (tag.hasPrefix("W/") ? String(tag.dropFirst(2)) : tag) == file.etag
            }
        }
        return Reply(
            status: isKnown ? 304 : 200,
            headers: Headers([("content-type", file.kind), ("cache-control", "no-cache"), ("etag", file.etag)]),
            body: isKnown ? Data() : file.content)
    }

    // MARK: Pairing

    private func pair(_ access: Access, _ headers: Headers, body: Data, now: Int) throws -> Reply {
        struct Typed: Decodable { var code: String }
        struct Paired: Encodable { var can_change: Bool }
        let typed = try JSON.read(Typed.self, body)
        let canChange = try enterCode(typed.code, isMac: false, now: now) == .phone(canChange: true)
        let token = Secret.token()
        let agent = headers["user-agent"].flatMap { Headers.isText($0) ? $0 : nil } ?? ""
        let device = Device(
            id: Secret.uuid(), name: PairingCodes.deviceName(agent), canChange: canChange, createdAt: now, lastSeenAt: now)
        // Pairing a phone again leaves no second entry.
        try database.add(device, tokenHash: Secret.hash(token), replacing: access.from?.device.id)
        log("paired phone \(device.id.prefix(8))")
        try sendDevices()
        var reply = try Reply.json(200, Paired(can_change: canChange))
        setCookie(&reply, access.address, token)
        return reply
    }

    private func setCookie(_ reply: inout Reply, _ address: Address, _ token: String) {
        let secure = address == .published ? " Secure;" : ""
        reply.headers.set(
            "set-cookie", "\(address.cookie)=\(token); Path=/; Max-Age=\(cookieAge); HttpOnly;\(secure) SameSite=Strict")
    }

    // MARK: Limits

    private func limits(_ zone: TimeZone, now: Int) throws -> LimitsAnswer {
        LimitsAnswer(
            refreshing: requests.refresh?.isRunning(now: now) == true,
            updated_at: updatedAt.map(Clock.utcText),
            accounts: try allAccounts().map { try accountLimits($0, zone, now: now) })
    }

    private func accountLimits(_ account: LinkAccount, _ zone: TimeZone, now: Int) throws -> LimitsAnswer.Account {
        var resources: [String: LimitsAnswer.Resource] = [:]
        for (name, resource) in account.resources.sorted(by: { $0.key < $1.key }) {
            var todayDelta: Int?
            if let window = resource.window, window >= Limits.longWindow {
                todayDelta = try database.todayDelta(account: account.key.rawValue, resource: name, now: now, zone: zone)
            }
            resources[name] = LimitsAnswer.Resource(resource: resource, todayDelta: todayDelta)
        }
        return LimitsAnswer.Account(
            account_id: account.key.rawValue, provider_kind: account.provider, provider_name: account.providerName,
            display_name: account.name, plan: account.plan, fetched_at: account.fetchedAt.map(Clock.utcText),
            stale: account.expiresAt.map { now > $0 } ?? false, problem: account.problem, resources: resources,
            titles: account.titles)
    }

    /// Asks the app to read the limits again unless it just did, and says whether that is running.
    private func refresh(now: Int) -> Bool {
        if let refresh = requests.refresh {
            if refresh.isRunning(now: now) { return true }
            if refresh.isRecent(now: now) { return false }
        }
        let id = Secret.uuid()
        requests.refresh = Refresh(id: id, macs: readers(now: now), now: now)
        request(id, .refresh, now: now)
        return true
    }

    // MARK: Apps

    private func apps(canChange: Bool, now: Int) -> AppsAnswer {
        var macs: [AppsAnswer.Mac] = []
        if let seats = report.seats {
            macs.append(AppsAnswer.Mac(id: macID, name: name.name, online: true, apps: apps(of: seats, report.accounts)))
        }
        for (id, other) in others.sorted(by: { $0.key < $1.key }) {
            let isOnline = other.isOnline(now: now)
            macs.append(AppsAnswer.Mac(
                id: id, name: other.name.name, online: isOnline, last_seen_at: isOnline ? nil : Clock.utcText(other.lastSeenAt),
                apps: other.report.seats.map { apps(of: $0, other.report.accounts) } ?? []))
        }
        return AppsAnswer(can_change: canChange, macs: macs)
    }

    /// The apps of a Mac that has these accounts.
    private func apps(of seats: MacReport.Seats, _ accounts: [LinkAccount]) -> [AppsAnswer.App] {
        seats.apps.filter { $0.presence != .notInstalled }.map { seat in
            AppsAnswer.App(
                app: seat.app, name: seat.app.displayName, presence: seat.presence, effect: seat.effect,
                changing_to: seats.busy.flatMap { $0.app == seat.app ? $0.account : nil }, problem: seat.problem,
                accounts: choices(seat, accounts))
        }
    }

    /// The accounts of an app in the order of CrossBar's own list: those it can use, then those that need a sign-in.
    private func choices(_ seat: SeatState, _ accounts: [LinkAccount]) -> [AppsAnswer.Choice] {
        var registered: [AccountKey] = []
        var listed: Set<AccountKey> = []
        for account in accounts where account.provider == seat.app.provider {
            // No sign-in names a local account, so it can't be told from the one an app uses.
            if !account.key.isLocal, listed.insert(account.key).inserted { registered.append(account.key) }
        }
        let known = seat.ready.union(seat.current)
        let unregistered = known.subtracting(listed).sorted { $0.rawValue < $1.rawValue }
        let keys = registered.filter(known.contains) + unregistered + registered.filter { !known.contains($0) }
        return keys.map { key in
            AppsAnswer.Choice(
                account_id: key, name: accountName(key), in_use: seat.current.contains(key),
                state: seat.ready.contains(key) ? "ready" : seat.ended?.contains(key) == true ? "ended" : "not_signed_in")
        }
    }

    private func accountName(_ key: AccountKey) -> String {
        if let account = report.accounts.first(where: { $0.key == key }) { return account.name }
        for (_, other) in others.sorted(by: { $0.key < $1.key }) {
            if let account = other.report.accounts.first(where: { $0.key == key }) { return account.name }
        }
        return "Account \(key.shortName)"
    }

    // MARK: Changes

    /// A change that a phone or, with `by`, another Mac asks for.
    func putChange(_ id: String, by: String?, body: Data, now: Int) throws -> Reply {
        // The app is read as text, so that one this version doesn't know is not found rather than unreadable.
        struct Asked: Decodable {
            var mac: String
            var app: String
            var account_id: String
            var confirmed_sessions: UInt?
        }
        let asked = try JSON.read(Asked.self, body)
        guard Secret.isUUID(id) else { throw Failure.badRequest }
        guard let app = SeatApp(rawValue: asked.app) else {
            guard requests.change(id) == nil else { throw Failure.idReused }
            _ = try seatsToChange(on: asked.mac, now: now)
            throw Failure.notFound
        }
        let wish = LinkWish(
            mac: asked.mac, app: app, account: AccountKey(rawValue: asked.account_id),
            confirmedSessions: asked.confirmed_sessions.map { Int(clamping: $0) })
        let (isNew, change) = try ask(id, wish, by: by, now: now)
        return try .json(isNew ? 202 : 200, change)
    }
}

private struct LimitsAnswer: Encodable {
    /// A resource as it came, with the points used today beside its other fields.
    struct Resource: Encodable {
        var resource: LimitResource
        var todayDelta: Int?

        private enum CodingKeys: String, CodingKey { case todayDelta = "today_delta" }

        func encode(to encoder: any Encoder) throws {
            try resource.encode(to: encoder)
            var added = encoder.container(keyedBy: CodingKeys.self)
            try added.encodeIfPresent(todayDelta, forKey: .todayDelta)
        }
    }

    struct Account: Encodable {
        var account_id: String
        var provider_kind: String
        var provider_name: String
        var display_name: String
        var plan: String?
        var fetched_at: String?
        var stale: Bool
        var problem: String?
        var resources: [String: Resource]
        var titles: [String: String]?
    }

    var refreshing: Bool
    var updated_at: String?
    var accounts: [Account]
}

private struct AppsAnswer: Encodable {
    struct Mac: Encodable {
        var id: String
        var name: String
        /// Another Mac shows as it was when it isn't online, and can't be changed.
        var online: Bool
        var last_seen_at: String?
        var apps: [App]
    }

    struct App: Encodable {
        var app: SeatApp
        var name: String
        var presence: SeatPresence
        var effect: SeatEffect
        var changing_to: AccountKey?
        var problem: String?
        var accounts: [Choice]
    }

    struct Choice: Encodable {
        var account_id: AccountKey
        var name: String
        var in_use: Bool
        var state: String
    }

    var can_change: Bool
    var macs: [Mac]
}
