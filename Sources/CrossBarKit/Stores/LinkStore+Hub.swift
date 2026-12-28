import CrossBarLink
import Foundation

/// This Mac on its way to becoming the hub.
///
/// The history is copied while the hub so far keeps working. Then the hub agrees, once, and from then on sends every
/// Mac here. Whatever fails before that leaves everything as it was. After it, a Mac that was stopped in between
/// learns from the hub so far that it is the hub, and finishes.
extension LinkStore {
    struct TakeOverTiming {
        var ready: Duration = .seconds(20)
        var address: Duration = .seconds(60)
        var step: Duration = .seconds(60)
        /// How long to ask for an answer that got lost. The hub so far waits 5 minutes for this Mac.
        var answer: Duration = .seconds(330)
        var retry: Duration = .seconds(2)
        var poll: Duration = .milliseconds(50)
    }

    /// How far back the last copy goes when nobody remembers when the first one began.
    private static let lateReadings = 7 * 86_400

    func takeOver(_ move: LinkHubMove) {
        guard takingOver == nil, move.id != lastTakeOver, let hub = mainMac else { return }
        lastTakeOver = move.id
        takingOver = Task {
            do {
                try await becomeHub(in: hub)
            } catch {
                guard !Task.isCancelled else { return }
                AppLog.warn(.link, "this Mac didn't become the hub: \(error.localizedDescription)")
                if (error as? HandOverLost) == nil {
                    server?.send(.stopTakingOver)
                    await hub.giveUp((error as? MainMacError)?.message ?? "CrossBar couldn't copy the history to that Mac.")
                }
                takingOver = nil
                apply()
            }
        }
    }

    /// The hub so far may have agreed or not, and will say so when it can be reached again.
    private struct HandOverLost: Error {}

    private func becomeHub(in hub: MainMacLink) async throws {
        let startedAt = Int(Date().timeIntervalSince1970)
        var page = try await hub.archive(after: "", since: nil)
        let phone = servesPhone || page.servesPhone
        let origin = try await runAsHub(phone: phone)
        server?.send(.takeOver(id: hub.main.id, name: hub.main.name, origin: hub.main.origin))
        try await wait(takeOverTiming.step) { self.hubToken != nil }
        guard let token = hubToken else { throw MainMacError("CrossBar couldn't start the hub on that Mac.") }
        while true {
            try await take(page)
            guard let next = page.next else { break }
            page = try await hub.archive(after: next, since: nil)
        }
        try await handOver(from: hub, origin: origin, token: token)
        await finish(hub, phone: phone, since: startedAt)
    }

    /// Starts the server for the other Macs and returns its address.
    private func runAsHub(phone: Bool) async throws -> String {
        guard let server else { throw MainMacError("CrossBar couldn't start the hub on that Mac.") }
        (serverMacs, serverUsage, hubToken) = (LinkMacs(), OtherMacsUsage(), nil)
        let before = timesReady
        server.run(hello(phone: phone, macs: true, forwards: false))
        try await wait(takeOverTiming.ready) { self.timesReady > before }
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

    private func take(_ page: MainMacLink.ArchivePage) async throws {
        let before = pagesTaken
        server?.send(.takePage(page.content))
        try await wait(takeOverTiming.step) { self.pagesTaken > before }
    }

    private func handOver(from hub: MainMacLink, origin: String, token: String) async throws {
        let end = ContinuousClock.now + takeOverTiming.answer
        while true {
            do {
                return try await hub.handOver(origin: origin, token: token)
            } catch let error as MainMacError {
                throw error
            } catch {
                guard ContinuousClock.now < end else { throw HandOverLost() }
                try await Task.sleep(for: takeOverTiming.retry)
            }
        }
    }

    /// Copies what came in since the first copy, and makes this Mac the hub for good.
    private func finish(_ hub: MainMacLink, phone: Bool?, since: Int) async {
        var phone = phone, after: String? = ""
        let end = ContinuousClock.now + takeOverTiming.answer
        while let place = after, ContinuousClock.now < end, !Task.isCancelled {
            do {
                let page = try await hub.archive(after: place, since: since)
                try await take(page)
                phone = phone ?? page.servesPhone
                after = page.next
            } catch {
                // The hub so far starts its server over just now.
                try? await Task.sleep(for: takeOverTiming.retry)
            }
        }
        if after != nil { AppLog.warn(.link, "the last readings could not be copied from the hub so far") }
        guard !Task.isCancelled, mainMac === hub else { return }
        adopt(phone: phone ?? servesPhone, macs: true, forwards: false)
        storage.remove()
        usageFile?.remove()
        leaveMainMac()
        (usageElsewhere, takingOver) = (serverUsage, nil)
        show(serverMacs)
        usageDidChange()
        AppLog.notice(.link, "this Mac is the hub now")
        Task { await hub.leaveMoved() }
    }

    /// The hub so far says that it is this Mac: it was stopped before it could finish.
    private func resumeTakingOver(from hub: MainMacLink) {
        guard takingOver == nil else { return }
        takingOver = Task {
            do {
                _ = try await runAsHub(phone: servesPhone)
                await finish(hub, phone: nil, since: Int(Date().timeIntervalSince1970) - Self.lateReadings)
                // The server runs without the page so far.
                if servesPhone { apply() }
            } catch {
                AppLog.warn(.link, "this Mac could not finish becoming the hub: \(error.localizedDescription)")
                takingOver = nil
                try? await Task.sleep(for: .seconds(60))
                if mainMac === hub { resumeTakingOver(from: hub) }
            }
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
        do {
            try storage.replace(with: hub)
        } catch {
            AppLog.warn(.link, "the new hub could not be saved: \(error.localizedDescription)")
        }
        usageFile?.write(.init(main: hub.id, names: macNames, usage: usageElsewhere))
        leaving = old
        follow(hub, usage: usageElsewhere)
    }

    /// This Mac was the hub until now.
    func handedOver(to hub: MainMac) {
        if mainMac?.main.id != hub.id {
            do {
                try storage.write(hub)
            } catch {
                // The server says it again when it starts over.
                return AppLog.warn(.link, "the new hub could not be saved: \(error.localizedDescription)")
            }
            adopt(phone: false, macs: false, forwards: true)
            usageFile?.write(.init(main: hub.id, names: macNames, usage: usageElsewhere))
            follow(hub, usage: usageElsewhere)
            server?.send(.followed)
            apply()
        } else {
            server?.send(.followed)
        }
    }
}
