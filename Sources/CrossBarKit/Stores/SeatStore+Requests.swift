import CrossBarAccounts
import CrossBarSeats
import Foundation

/// What the command line tool and phones ask for, and what they are told.
extension SeatStore {
    // MARK: Phones

    enum PhoneChange: Equatable, Sendable {
        case done
        case needsConfirmation(ChangePlan)
        case failed(String)
    }

    /// Changes one app for a phone. An app that has to quit is confirmed there first, with the number of sessions
    /// that would end; `confirmedSessions` is what the user agreed to.
    func changeForPhone(_ app: SeatApp, to account: AccountKey, confirmedSessions: Int?) async -> PhoneChange {
        func failed(_ message: String) -> PhoneChange { .failed(SeatsReport.withoutAddresses(message)) }
        let signingIn = "Someone is signing in to \(app.displayName) on this Mac."
        guard account.provider == app.provider else { return failed("\(app.displayName) can't use this account.") }
        guard !isBusy else { return failed(SeatError.otherChange.message) }
        // A change would give up that sign-in.
        guard pendingSignIns[app] == nil else { return failed(signingIn) }
        let plan = await plan(app, to: account)
        if let refusal = plan.refusal { return failed(refusal) }
        if plan.isCurrent {
            await refresh()
            return .done
        }
        if plan.effect == .restartsApp, confirmedSessions.map({ plan.runningSessions > $0 }) ?? true {
            return .needsConfirmation(plan)
        }
        // One can have begun meanwhile.
        guard pendingSignIns[app] == nil else { return failed(signingIn) }
        do {
            try await apply(app, account) { [controller] in
                try await controller.change(app, to: account, ending: confirmedSessions.map(SessionLimit.upTo) ?? .none)
            }
            return .done
        } catch let error as SessionsRunning {
            // The phone asks again, so there is nothing to tell the user of this Mac.
            dismissFailure(of: app)
            return .needsConfirmation(error.plan)
        } catch {
            AppLog.error(.auth, "\(app.displayName) could not be changed to \(logName(account)) from a phone: \(Self.logText(error))")
            await refresh()
            return failed(error.localizedDescription)
        }
    }

    // MARK: Command line

    /// Does what the command line tool asked, and answers with the state after it.
    func answer(_ request: SeatsRequest) async -> SeatsReply {
        switch request {
        case .state:
            await refresh()
            return reply()
        case .use(let app, let account, let endsSessions):
            return await use(app, account, endsSessions: endsSessions)
        }
    }

    private func use(_ app: SeatApp, _ account: AccountKey, endsSessions: Bool) async -> SeatsReply {
        guard !isBusy else { return reply(error: SeatError.otherChange.message) }
        let plan = await plan(app, to: account)
        if plan.isCurrent, plan.refusal == nil {
            await refresh()
            return reply(.alreadyActive)
        }
        if plan.refusal == nil, plan.runningSessions > 0, !endsSessions {
            await refresh()
            return reply(error: confirmationMessage(plan))
        }
        let mayQuit = plan.effect == .restartsApp && (plan.runningSessions == 0 || endsSessions)
        let limit: SessionLimit = mayQuit ? .upTo(plan.runningSessions) : .none
        if let failure = await change(app, to: account, ending: limit, suggestYes: !endsSessions) { return reply(error: failure) }
        return reply(.changed)
    }

    func confirmationMessage(_ plan: ChangePlan) -> String {
        let sessions = plan.runningSessions == 1 ? "1 Code session" : "\(plan.runningSessions) Code sessions"
        return "\(plan.app.displayName) has to quit and reopen, which ends \(sessions) running in it. Add --yes to go ahead."
    }

    private func reply(_ outcome: SeatsReply.Outcome? = nil, error: String? = nil) -> SeatsReply {
        SeatsReply(report: SeatsReport(savedAt: Date(), states: states), outcome: outcome, error: error)
    }
}
