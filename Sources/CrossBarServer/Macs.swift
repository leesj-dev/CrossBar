import CrossBarMessages
import Foundation

struct ReportedMac {
    var accounts: [LinkAccount] = []
    var seats: MacReport.Seats?
    var costs: [String: [LinkCost]] = [:]
    var sessionsWanted = 0
}

/// Another Mac, as far as it has reported.
struct OtherMac {
    /// Its entry among the devices.
    var device = ""
    var name = LinkOwnName(name: "", namedAt: 0)
    /// Whether its CrossBar can follow the hub to another Mac.
    var canMove = false
    var clockOffset: Int?
    var report = ReportedMac()
    /// When it was last seen as far as the database knows.
    var storedLastSeenAt = 0
    /// When it last asked for news since this server started.
    var askedAt: Int?
    var onlineFor = ServerTiming().macOnlineFor
    /// Whether it has told everything since this server started, and not only a part that changed.
    var isKnown = false

    var lastSeenAt: Int { askedAt ?? storedLastSeenAt }

    func isOnline(now: Int) -> Bool {
        guard let askedAt else { return false }
        let (end, overflow) = askedAt.addingReportingOverflow(onlineFor)
        return overflow ? askedAt > 0 : now < end
    }
}

enum MacRoute: Equatable {
    case pair, state, read(SharedTopic), store(SharedTopic), updates, request(String), change(String), leave
    /// Names a Mac.
    case name
    /// Makes a code for one more Mac.
    case invite, cancelInvitation
    /// Makes another Mac the hub.
    case hub
    /// What the next hub copies.
    case archive
    case handOver, giveUp
}

extension ServerState {
    private static let longestMacName = 100

    /// A name without what can't be shown, or nil if nothing is left.
    static func macName(_ name: String) -> String? {
        var scalars = name.unicodeScalars[...]
        while scalars.first?.properties.isWhitespace == true { scalars.removeFirst() }
        while scalars.last?.properties.isWhitespace == true { scalars.removeLast() }
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: scalars.lazy.filter { $0.properties.generalCategory != .control }.prefix(longestMacName))
        return kept.isEmpty ? nil : String(kept)
    }

    /// The order in which the other Macs are gone through, so that the same things give the same answers.
    private var orderedOthers: [(id: String, mac: OtherMac)] {
        others.sorted { $0.key < $1.key }.map { (id: $0.key, mac: $0.value) }
    }

    /// Takes the Macs from the database, and keeps what the known ones have reported.
    func knowMacs() throws {
        let devices = try database.devices()
        try database.connection.transaction { try keepHistory(of: devices) }
        knowMacs(devices)
    }

    func keepHistory(of devices: [Device]) throws {
        let macs = Set(devices.compactMap(\.mac)).union([macID])
        try database.keep(.usage, of: macs)
        // Titles and folders stay here only while other Macs may see them.
        try database.keep(.sessions, of: servesMacs ? macs : [])
    }

    func knowMacs(_ devices: [Device]) {
        var before = others
        others = [:]
        for device in devices {
            guard let mac = device.mac else { continue }
            var other = before.removeValue(forKey: mac) ?? OtherMac()
            // It was connected again, perhaps after its CrossBar was installed anew.
            if other.device != device.id { other = OtherMac() }
            other.onlineFor = macOnlineFor
            other.device = device.id
            other.name = LinkOwnName(name: device.name, namedAt: device.namedAt)
            other.storedLastSeenAt = device.lastSeenAt
            others[mac] = other
        }
    }

    /// The most that this app or a Mac that is on asks for.
    func sessionsWanted(now: Int) -> Int {
        others.values.reduce(report.sessionsWanted) { most, mac in
            mac.isOnline(now: now) ? max(most, mac.report.sessionsWanted) : most
        }
    }

    /// Tells the app about the other Macs if anything about them changed. Logs its errors.
    func tellMacs(now: Int) {
        settleMove(now: now)
        guard servesMacs, !others.isEmpty || told != nil else { return }
        let view = macsNews(for: macID, now: now)
        if view != told {
            told = view
            events.append(.macs(view))
        }
        let wanted = sessionsWanted(now: now)
        if wanted != toldSessionsWanted {
            toldSessionsWanted = wanted
            events.append(.sessionsWanted(max(LinkSession.first, wanted)))
        }
        do { try tell(.usage) } catch { logDatabase(error) }
        do { try tell(.sessions) } catch { logDatabase(error) }
    }

    private func tell(_ topic: SharedTopic) throws {
        let last = try database.revision(topic, for: macID)
        while toldShared[topic] != last {
            let known = toldShared[topic] ?? ""
            // After an error the app gets everything again.
            toldShared[topic] = nil
            let news = try database.news(topic, for: macID, after: known)
            toldShared[topic] = news.revision
            switch topic {
            case .usage: events.append(.usage(news.shown()))
            case .sessions: events.append(.sessions(news.shown()))
            }
        }
    }

    /// What `mac` sees of the others, with the changes it asked for.
    func macsNews(for mac: String, now: Int) -> LinkMacs {
        var macs: [LinkMac] = []
        if mac != macID {
            macs.append(Self.seen(macID, name.name, lastSeenAt: nil, report.seats, report.accounts))
        }
        for (id, other) in orderedOthers where id != mac {
            let lastSeenAt = other.isOnline(now: now) ? nil : other.lastSeenAt
            macs.append(Self.seen(id, other.name.name, lastSeenAt: lastSeenAt, other.report.seats, other.report.accounts))
        }
        return LinkMacs(macs: macs, changes: requests.asked(by: mac).map(\.shown), move: hubPhase.shown, page: servesPhones)
    }

    /// A Mac as the others see it.
    private static func seen(
        _ id: String, _ name: String, lastSeenAt: Int?, _ seats: MacReport.Seats?, _ accounts: [LinkAccount]
    ) -> LinkMac {
        let apps = seats?.apps ?? []
        var used: Set<AccountKey> = []
        for app in apps {
            used.formUnion(app.current)
            used.formUnion(app.ready)
            used.formUnion(app.ended ?? [])
        }
        let names = accounts.filter { used.contains($0.key) }.map { ($0.key, $0.name) }
        return LinkMac(
            id: id, name: name, isOnline: lastSeenAt == nil, lastSeenAt: lastSeenAt, apps: apps, busy: seats?.busy,
            names: Dictionary(names) { _, last in last })
    }

    // MARK: All Macs together

    /// The accounts of this Mac in its order, then those only another Mac has. Of several readings of an account
    /// the last one counts, as a whole.
    func allAccounts() -> [LinkAccount] {
        var all = report.accounts
        var places: [AccountKey: Int] = [:]
        for (index, account) in all.enumerated() where places[account.key] == nil { places[account.key] = index }
        for account in orderedOthers.flatMap(\.mac.report.accounts) {
            guard let index = places[account.key] else {
                places[account.key] = all.count
                all.append(account)
                continue
            }
            guard let time = account.fetchedAt, all[index].fetchedAt.map({ time > $0 }) ?? true else { continue }
            let name = all[index].name
            all[index] = account
            all[index].name = name
        }
        return all
    }

    /// What all Macs spent. The very same cost at the same time on two Macs comes from a copied log.
    func allCosts() -> [String: [LinkCost]] {
        var steps: [String: [Int: [Double]]] = [:]
        for spent in [report.costs] + orderedOthers.map(\.mac.report.costs) {
            for (provider, list) in spent {
                for cost in list {
                    let known = steps[provider]?[cost.start] ?? []
                    if !known.contains(where: { abs($0 - cost.dollars) < 1e-9 }) {
                        steps[provider, default: [:]][cost.start, default: []].append(cost.dollars)
                    }
                }
            }
        }
        return steps.mapValues { starts in
            starts.sorted { $0.key < $1.key }.map { start, dollars in
                // Sums of huge numbers can't be written as JSON.
                let sum = dollars.reduce(0, +)
                return LinkCost(start: start, dollars: min(max(sum, -.greatestFiniteMagnitude), .greatestFiniteMagnitude))
            }
        }
    }

    /// The Macs to ask for new readings: this one, and those that have an account it doesn't read.
    func readers(now: Int) -> [String] {
        let own = Set(report.accounts.filter { $0.fetchedAt != nil || $0.problem != nil }.map(\.key))
        let more = orderedOthers.filter { _, other in
            other.isOnline(now: now) && other.report.accounts.contains { !own.contains($0.key) }
        }
        return [macID] + more.map(\.id)
    }

    // MARK: Changes

    /// Starts a change on any Mac. `by` is the Mac that asks, or nil for a phone. Says whether it is new.
    func ask(_ id: String, _ wish: LinkWish, by: String?, now: Int) throws -> (isNew: Bool, change: Change) {
        if let change = requests.change(id) {
            guard change.wish == wish, change.by == by else { throw Failure.idReused }
            return (false, change)
        }
        let seats = try seatsToChange(on: wish.mac, now: now)
        guard let seat = seats.apps.first(where: { $0.app == wish.app }) else { throw Failure.notFound }
        guard seat.ready.contains(wish.account) else { throw Failure.notReady }
        guard !requests.isChanging(mac: wish.mac, app: wish.app) else { throw Failure.busy }
        log("change \(id.prefix(8)): sent")
        if wish.mac == macID {
            request(id, .change(wish.app, to: wish.account, confirmedSessions: wish.confirmedSessions), now: now)
        }
        return (true, requests.add(id, wish, by: by, now: now))
    }

    /// The apps of a Mac that can be asked for a change now.
    func seatsToChange(on mac: String, now: Int) throws -> MacReport.Seats {
        if mac == macID {
            guard let seats = report.seats else { throw Failure.starting }
            return seats
        }
        guard let other = others[mac] else { throw Failure.notFound }
        guard other.isOnline(now: now) else { throw Failure.offline }
        guard let seats = other.report.seats else { throw Failure.starting }
        return seats
    }

    /// This Mac's user asks for a change on another one. The app learns how it goes from `macs`.
    func changeElsewhere(_ id: String, _ wish: LinkWish, now: Int) {
        guard Secret.isUUID(id) else { return }
        do {
            _ = try ask(id, wish, by: macID, now: now)
        } catch {
            if requests.change(id) == nil {
                requests.refuse(id, wish, by: macID, reason: (error as? Failure ?? .internalError).text, now: now)
            }
        }
    }
}
