import CrossBarAccounts
import CrossBarLink
import Foundation

struct HubTakeOver {
    enum Phase: Equatable {
        case idle, starting, copying
        case offering(since: Int, phone: Bool)
        case waiting, finishing, discarding
    }

    var phase = Phase.idle
    var id: String?
    var task: Task<Void, Never>?
    /// Saved before asking the hub, because it may agree even if the answer never arrives.
    var phone: Bool?
    /// Whether the hub is known to have agreed.
    var agreed = false
    /// What another Mac offered while a copy was dropped.
    var next: LinkHubMove?
    var ready = false
    var sessionsWanted = LinkSession.first
    var macs = LinkMacs()
    var known = OtherMacsContent()

    var keepsCopy: Bool { phase != .idle && phase != .discarding }

    /// What has to be done after a restart, which is all that is kept of a move.
    enum Unfinished: String { case copy, move }
    var unfinished: Unfinished? {
        if agreed { return .move }
        return phase == .copying || phase == .discarding ? .copy : nil
    }
}

/// This Mac on its way to becoming the hub.
///
/// The history is copied while the hub so far keeps working. Then the hub agrees, once, and from then on sends every
/// Mac here. Whatever fails before that leaves everything as it was. After it, a Mac that was stopped in between
/// learns from the hub so far that it is the hub, and finishes.
extension LinkStore {
    struct TakeOverTiming {
        var ready: Duration = .seconds(20)
        var address: Duration = .seconds(60)
        /// How long to ask for an answer that got lost. The hub so far waits 5 minutes for this Mac.
        var answer: Duration = .seconds(MacTiming.moveAnswer)
        var retry: Duration = .seconds(2)
        var poll: Duration = .milliseconds(50)
    }

    /// How far back the last copy goes when nobody remembers when the first one began.
    private static let lateReadings = 7 * 86_400

    func takeOver(_ move: LinkHubMove) {
        guard move.id != takeover.id, let hub = mainMac else { return }
        if takeover.phase == .discarding { takeover.next = move }
        guard takeover.phase == .idle else { return }
        takeover = HubTakeOver(phase: .starting, id: move.id)
        takeover.task = Task {
            do {
                try await becomeHub(in: hub)
            } catch {
                guard !Task.isCancelled else { return }
                AppLog.warn(.link, "this Mac didn't become the hub: \(error.localizedDescription)")
                takeover.task = nil
                if error is HandOverLost {
                    // Ask for fresh news. The last update may predate the offer.
                    takeover.phase = .waiting
                    follow(hub.main, known: known)
                } else {
                    discardCopy()
                    await hub.giveUp((error as? MainMacError)?.message ?? "CrossBar couldn't copy the history to that Mac.")
                }
            }
        }
    }

    func discardCopy() {
        takeover.task?.cancel()
        let started = takeover.phase != .starting
        takeover = HubTakeOver(phase: started ? .discarding : .idle, id: takeover.id)
        if started { retryDiscard() } else { apply() }
    }

    func retryDiscard() {
        guard let server else { return }
        takeover.task?.cancel()
        takeover.task = Task {
            while !Task.isCancelled {
                do {
                    if server.ready == nil {
                        server.run(hello(phone: servesPhone, macs: false, forwards: false))
                        try await wait(takeOverTiming.ready) { server.ready != nil }
                    }
                    try Task.checkCancellation()
                    try await server.stopTakingOver()
                    guard !Task.isCancelled else { return }
                    let next = takeover.next
                    takeover = HubTakeOver(id: takeover.id)
                    apply()
                    if let next { takeOver(next) }
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    discardFailed()
                    try? await Task.sleep(for: takeOverTiming.retry)
                }
            }
        }
    }

    func copied(_ macs: LinkMacs) {
        takeover.macs = macs
        // The hub only sends the others here once it has agreed. They may go back to sleep at once. One that slept since
        // this Mac was the hub before comes here anyway.
        guard !forwards, let mainMac, macs.macs.contains(where: { $0.isOnline && $0.id != mainMac.main.id }) else { return }
        switch takeover.phase {
        case .offering, .waiting: resumeTakingOver(from: mainMac)
        case .idle, .starting, .copying, .finishing, .discarding: break
        }
    }

    /// The hub so far may have agreed or not, and will say so when it can be reached again.
    private struct HandOverLost: Error {}

    private func becomeHub(in hub: MainMacLink) async throws {
        let startedAt = Int(Date().timeIntervalSince1970)
        var page = try await hub.archive(after: "", since: nil)
        try Task.checkCancellation()
        let originalPhone = servesPhone
        let phone = originalPhone || page.servesPhone
        let origin = try await runAsHub(phone: phone)
        try Task.checkCancellation()
        guard let server else { throw MainMacError("CrossBar couldn't start the hub on that Mac.") }
        takeover.phase = .copying
        let token = try await server.beginTakingOver(id: hub.main.id, name: hub.main.name)
        var first: String? = hub.main.id
        while true {
            try Task.checkCancellation()
            try await server.takePage(page.content, firstFrom: first)
            guard let next = page.next else { break }
            first = nil
            page = try await hub.archive(after: next, since: nil)
        }
        try Task.checkCancellation()
        takeover.phone = servesPhone == originalPhone ? phone : servesPhone
        takeover.phase = .offering(since: startedAt, phone: phone)
        try await handOver(from: hub, origin: origin, token: token)
        try Task.checkCancellation()
        (takeover.agreed, takeover.phase) = (true, .finishing)
        await finish(hub, phone: phone, since: startedAt)
    }

    /// Starts the server for the other Macs and returns its address.
    private func runAsHub(phone: Bool) async throws -> String {
        guard let server else { throw MainMacError("CrossBar couldn't start the hub on that Mac.") }
        takeover.ready = false
        server.run(hello(phone: phone, macs: true, forwards: false))
        try await wait(takeOverTiming.ready) { self.takeover.ready }
        var origin: String?
        try await wait(takeOverTiming.address) {
            switch self.address {
            case .working(let url): origin = url
            case .connecting: return false
            default: break
            }
            return true
        }
        if let origin { return origin }
        let reason = switch address {
        case .notInstalled: "That Mac needs Tailscale."
        case .off, .signedOut: "Turn on Tailscale on that Mac."
        case .awaitingApproval: "That Mac is waiting for approval in Tailscale."
        case .needsHTTPS: "Turn on MagicDNS and HTTPS Certificates in Tailscale."
        case .portTaken: "Another service uses the address of CrossBar on that Mac."
        case .connecting, .failed, .working: "Tailscale couldn't make that Mac available to other Macs."
        }
        throw MainMacError(reason)
    }

    private func handOver(from hub: MainMacLink, origin: String, token: String) async throws {
        let end = ContinuousClock.now + takeOverTiming.answer
        while true {
            do {
                return try await hub.handOver(origin: origin, token: token)
            } catch {
                try Task.checkCancellation()
                if hub.status == .moved { return }
                if error is MainMacError { throw error }
                guard ContinuousClock.now < end else { throw HandOverLost() }
                try await Task.sleep(for: takeOverTiming.retry)
            }
        }
    }

    /// Copies what came in since the first copy, and makes this Mac the hub for good.
    private func finish(_ hub: MainMacLink, phone: Bool, since: Int) async {
        var after: String? = ""
        let end = ContinuousClock.now + takeOverTiming.answer
        while let place = after, ContinuousClock.now < end, !Task.isCancelled {
            do {
                let page = try await hub.archive(after: place, since: since)
                try Task.checkCancellation()
                guard let server else { break }
                try await server.takePage(page.content, firstFrom: place.isEmpty ? hub.main.id : nil)
                after = page.next
            } catch {
                // The hub so far starts its server over just now.
                try? await Task.sleep(for: takeOverTiming.retry)
            }
        }
        if after != nil { AppLog.warn(.link, "the last readings could not be copied from the hub so far") }
        guard !Task.isCancelled, mainMac === hub else { return }
        let finalPhone = takeover.phone ?? phone
        settleAsHub(phone: finalPhone)
        if phone != finalPhone { apply() }
        Task { await hub.leaveMoved() }
    }

    /// With the copy that this Mac has.
    func settleAsHub(phone: Bool) {
        adopt(phone: phone, macs: true, forwards: false)
        let copy = takeover
        takeover = HubTakeOver(id: copy.id)
        storage.remove()
        otherMacsFile?.remove()
        leaveMainMac()
        known = copy.known
        receive(.sessionsWanted(copy.sessionsWanted))
        show(copy.macs)
        knownDidChange()
        AppLog.notice(.link, "this Mac is the hub now")
    }

    /// The hub so far agreed, but this Mac could not finish then.
    func resumeTakingOver(from hub: MainMacLink) {
        guard takeover.phase != .finishing, takeover.phase != .discarding else { return }
        takeover.agreed = true
        takeover.task?.cancel()
        if case .offering(let since, let phone) = takeover.phase {
            takeover.phase = .finishing
            takeover.task = Task { await finish(hub, phone: phone, since: since) }
            return
        }
        let phone = takeover.phone ?? servesPhone
        takeover.phone = phone
        let isRunning = takeover.ready && server?.ready != nil
        takeover.phase = .finishing
        takeover.task = Task {
            if !isRunning {
                while !Task.isCancelled {
                    do {
                        _ = try await runAsHub(phone: phone)
                        break
                    } catch {
                        guard !Task.isCancelled else { return }
                        AppLog.warn(.link, "this Mac could not finish becoming the hub: \(error.localizedDescription)")
                        try? await Task.sleep(for: .seconds(60))
                    }
                }
            }
            guard !Task.isCancelled, mainMac === hub else { return }
            await finish(hub, phone: phone, since: Int(Date().timeIntervalSince1970) - Self.lateReadings)
            if isRunning, !Task.isCancelled { apply() }
        }
    }

    private func wait(_ time: Duration, until isDone: () -> Bool) async throws {
        let end = ContinuousClock.now + time
        while !isDone() {
            try Task.checkCancellation()
            guard ContinuousClock.now < end else { throw MainMacError("CrossBar on that Mac took too long.") }
            try await Task.sleep(for: takeOverTiming.poll)
        }
    }

    // MARK: Following the hub

    /// The hub this Mac was connected to is another Mac now, which knows this one's token.
    func hubMoved(from old: MainMacLink, to hub: MainMac) {
        guard mainMac === old else { return }
        if hub.id == ownID { return resumeTakingOver(from: old) }
        if takeover.keepsCopy { discardCopy() }
        do {
            try storage.replace(with: hub)
        } catch {
            AppLog.warn(.link, "the new hub could not be saved: \(error.localizedDescription)")
        }
        otherMacsFile?.write(.init(main: hub.id, names: macNames, known: known))
        leaving = old
        follow(hub, known: known)
    }

    /// This Mac was the hub until now.
    func handedOver(to hub: MainMac) {
        if readingID != nil {
            waitingToFollow = hub
            return
        }
        // With the last copy still to come, `mainMac` is the hub before this one, which can be the next one again.
        if mainMac?.main.id != hub.id || takeover.phase == .finishing {
            do {
                try storage.write(hub)
            } catch {
                // The server says it again when it starts over.
                return AppLog.warn(.link, "the new hub could not be saved: \(error.localizedDescription)")
            }
            if takeover.phase == .finishing {
                // The Macs that came here already chose yet another hub.
                takeover.task?.cancel()
                takeover = HubTakeOver(id: takeover.id)
                if mainMac?.main.id != hub.id { leaving = mainMac }
            }
            adopt(phone: false, macs: false, forwards: true)
            otherMacsFile?.write(.init(main: hub.id, names: macNames, known: known))
            follow(hub, known: known)
            server?.send(.followed)
            apply()
        } else {
            server?.send(.followed)
        }
    }
}
