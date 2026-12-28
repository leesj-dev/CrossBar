import CrossBarLink
import CrossBarSeats
import CrossBarSessions
import CrossBarUsage
import Foundation

/// Tells the server and the main Mac what the stores know, and carries out what a phone or another Mac asks for.
/// Accounts are named by key and by the name CrossBar shows; no email address is sent that isn't an account's name.
@MainActor
final class LinkBridge {
    /// The container owns the bridge.
    private unowned let container: AppContainer
    private let link: LinkStore
    private let now: () -> Date
    private let delay: Duration

    private enum Part { case limits, seats }
    private var changed: Set<Part> = []
    private var sending: Task<Void, Never>?
    private var sentCosts: [String: [LinkCost]]?
    private var sentUsage: [Int: [UsagePart]]?
    private var sentSessions: [Int: [LinkSession]]?
    private var readingSessions: Task<Void, Never>?
    /// Something changed while the sessions were read.
    private var hasToReadAgain = false
    /// How many sessions of each other Mac the tab wants to show.
    private var sessionsWanted = LinkSession.first
    /// The last requests, oldest first, with how they ended. Nil while one is carried out.
    private var handled: [(id: String, result: LinkResult?)] = []
    private static let handledLimit = 20

    init(container: AppContainer, now: @escaping () -> Date = { Date() }, delay: Duration = .milliseconds(200)) {
        self.container = container
        link = container.link
        self.now = now
        self.delay = delay
        container.dataStore.didChange = { [weak self] in self?.note(.limits) }
        container.accountKeys.didChange = { [weak self] in self?.note(.limits) }
        container.seats.didChange = { [weak self] in self?.note(.seats) }
        container.usageHistory.didChange = { [weak self] in
            self?.sendCosts()
            self?.sendUsage()
            self?.sendSessions()
        }
        link.knownDidChange = { [weak self] in self?.takeKnown() }
        link.sessionsWantedDidChange = { [weak self] in self?.sendSessions() }
        container.sessionList.onWanted = { [weak self] in
            self?.sessionsWanted = $0
            self?.link.send(.sessionsWanted($0))
        }
        takeKnown()
        link.onReady = { [weak self] in self?.sendAll() }
        link.onRequest = { [weak self] in self?.receive($0) }
    }

    // MARK: Sending

    /// An account was renamed, which changes neither its reading nor its key.
    func accountsChanged() { note(.limits) }

    /// Changes come in bursts, so they are collected for a moment.
    private func note(_ part: Part) {
        guard link.isReady else { return }
        changed.insert(part)
        guard sending == nil else { return }
        sending = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard let self else { return }
            sending = nil
            let parts = changed
            changed = []
            if parts.contains(.limits) { sendLimits() }
            if parts.contains(.seats) { sendSeats() }
        }
    }

    private func sendAll() {
        (sentCosts, sentUsage, sentSessions) = (nil, nil, nil)
        sendLimits()
        sendSeats()
        sendCosts()
        sendUsage()
        if sessionsWanted > LinkSession.first { link.send(.sessionsWanted(sessionsWanted)) }
        sendSessions()
    }

    private func sendLimits() { link.send(.limits(accounts)) }

    private func sendSeats() {
        // Nothing has been read yet.
        guard !container.seats.states.isEmpty else { return }
        let seats = container.seats
        // The report takes addresses out of the apps' problems.
        let report = SeatsReport(savedAt: now(), states: seats.states)
        let busy = seats.busy.flatMap { app in seats.busyAccount.map { LinkBusy(app: app, account: $0) } }
        link.send(.seats(report.states, busy: busy))
    }

    private func sendCosts() {
        guard link.isReady, container.usageHistory.lastRefreshedAt != nil else { return }
        let costs = Self.costs(container.usageHistory.ownReport)
        guard costs != sentCosts else { return }
        sentCosts = costs
        link.send(.costs(costs))
    }

    /// The days that changed since they were sent.
    private func sendUsage() {
        guard link.isReady, container.usageHistory.lastRefreshedAt != nil else { return }
        let days = container.usageHistory.ownReport.parts
        guard days != sentUsage else { return }
        let changed = LinkUsage(days, since: sentUsage)
        sentUsage = days
        for piece in changed.pieces() { link.send(.usage(piece)) }
    }

    /// Reads the newest sessions, as many as another Mac shows, and sends what changed.
    private func sendSessions() {
        guard link.sharesSessions else { return }
        guard readingSessions == nil else { return hasToReadAgain = true }
        readingSessions = Task { [weak self, link, list = container.sessionList] in
            let sessions = await list.newest(link.sessionsWanted)
            guard let self else { return }
            readingSessions = nil
            if hasToReadAgain {
                hasToReadAgain = false
                return sendSessions()
            }
            guard link.sharesSessions else { return }
            let days = Dictionary(grouping: sessions.map(LinkSession.init), by: \.day)
            guard days != sentSessions else { return }
            let changed = LinkSessions(days, since: sentSessions)
            sentSessions = days
            for piece in changed.pieces() { link.send(.sessions(piece)) }
        }
    }

    /// Hands what the other Macs told to the tabs.
    private func takeKnown() {
        func name(_ id: String) -> String { link.macNames[id] ?? "Other Mac" }
        container.usageHistory.setOtherMacs(link.known.usage.macs.map { id, days in
            OtherMacUsage(id: id, name: name(id), days: days)
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) })
        let online = link.onlineMacs
        container.sessionList.setOtherMacs(link.known.sessions.macs.map { id, days in
            let device = SessionDevice(id: id, name: name(id)), isOnline = online.contains(id)
            return OtherMacSessions(
                isOnline: isOnline, sessions: days.values.joined().compactMap { $0.summary(on: device, isOnline: isOnline) })
        })
    }

    static func costs(_ report: UsageReport) -> [String: [LinkCost]] {
        var costs: [String: [LinkCost]] = [:]
        for key in ["claude", "codex", "antigravity", "antigravityOther"] {
            costs[key] = (report.tenMinuteCosts[key] ?? [:]).filter { $0.value > 0 }
                .map { LinkCost(start: $0.key, dollars: $0.value) }.sorted { $0.start < $1.start }
        }
        return costs
    }

    /// CrossBar's accounts in the user's order. One whose key isn't known yet is left out. Of two cards for the same
    /// account, the one read last counts.
    private var accounts: [LinkAccount] {
        let (layout, dataStore, keys) = (container.layout, container.dataStore, container.accountKeys.keys)
        var newest: [AccountKey: (id: String, readAt: Date)] = [:]
        let providers = layout.orderedProviders()
        for provider in providers {
            guard let key = keys[provider.id] else { continue }
            let readAt = dataStore.snapshots[provider.id]?.refreshedAt ?? .distantPast
            if newest[key].map({ readAt > $0.readAt }) ?? true { newest[key] = (provider.id, readAt) }
        }
        return providers.compactMap { provider in
            guard let key = keys[provider.id], newest[key]?.id == provider.id else { return nil }
            let snapshot = dataStore.snapshots[provider.id]
            return LinkAccount(
                key: key, provider: provider.kind.rawValue, providerName: provider.displayName, name: provider.accountName,
                plan: snapshot?.plan, problem: dataStore.notice(for: provider.id).map(SeatsReport.withoutAddresses),
                // The same for a reading that comes back from the cache, which cuts the fraction as well.
                fetchedAt: snapshot.map { Self.seconds($0.refreshedAt) }, expiresAt: snapshot.map { Self.seconds($0.staleAt) },
                resources: snapshot.map {
                    LimitsEnvelope.resources(of: $0, descriptors: layout.registry.descriptors(for: provider.id))
                } ?? [:])
        }
    }

    private static func seconds(_ date: Date) -> Int { Int(date.timeIntervalSince1970.rounded(.down)) }

    // MARK: Requests

    private func receive(_ request: LinkRequest) {
        if let known = handled.first(where: { $0.id == request.id }) {
            if let result = known.result { link.send(.result(id: request.id, result)) }
            return
        }
        // Whoever asked has been told by now that nothing was done.
        guard now().timeIntervalSince1970 < TimeInterval(request.expiresAt) else { return }
        handled.append((request.id, nil))
        if handled.count > Self.handledLimit { handled.removeFirst() }
        link.send(.started(id: request.id))
        Task {
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Answering another device")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let result = await carryOut(request.kind)
            if let index = handled.firstIndex(where: { $0.id == request.id }) { handled[index].result = result }
            link.send(.result(id: request.id, result))
        }
    }

    /// The new state goes out before the result, so the phone has it when it reads that the request is done.
    private func carryOut(_ kind: LinkRequest.Kind) async -> LinkResult {
        switch kind {
        case .refresh:
            AppLog.notice(.link, "refresh requested from another device")
            await container.refreshForRequest(accountIDs: container.layout.orderedProviders().map(\.id))
            await container.seats.refresh()
            sendLimits()
            sendSeats()
            return .done
        case .change(let app, let account, let confirmedSessions):
            AppLog.notice(.link, "account change of \(app.displayName) requested from another device")
            let change = await container.seats.changeForPhone(app, to: account, confirmedSessions: confirmedSessions)
            sendSeats()
            return result(change)
        }
    }

    private func result(_ change: SeatStore.PhoneChange) -> LinkResult {
        switch change {
        case .done:
            return .done
        case .failed(let message):
            return .failed(message)
        case .needsConfirmation(let plan):
            let question = SeatChangeFlow.Question(
                app: plan.app, account: plan.account, isSignIn: false, sessions: plan.runningSessions)
            // Without the addresses of accounts that are only in an app.
            let names = SeatRows(states: [], providers: container.layout.orderedProviders(), keys: container.accountKeys.keys)
            return .needsConfirmation(
                sessions: plan.runningSessions, title: question.title(names.title(for: plan.account)), message: question.message,
                confirm: question.confirm)
        }
    }
}
