import Foundation

/// A sign-in somebody has just made in the browser, in the form a saved copy has. It is only ever in memory
/// until `SeatController.adopt` puts it in place.
public struct NewSignIn: Equatable, Sendable {
    public let app: SeatApp
    let identity: String
    let payload: Data
    /// The address it names.
    public let email: String?

    public init(app: SeatApp, identity: String, payload: Data, email: String?) {
        self.app = app
        self.identity = identity
        self.payload = payload
        self.email = email
    }

    public var account: AccountKey { app.key(identity) }
}

/// Signs in to an account of Claude Code or Codex through the browser, apart from the sign-in the app has.
public protocol BrowserSignIn: Sendable {
    /// Opens the browser and waits for the user. Cancelling ends it. Nothing of it is left on the disk or in
    /// the Keychain either way. One at a time.
    func signIn(to app: SeatApp, email: String?) async throws -> NewSignIn
    /// Clears what a run of CrossBar that was cut short has left.
    func clearLeftovers() async
}

/// For a controller that must not open a browser.
public struct NoBrowserSignIn: BrowserSignIn {
    public init() {}
    public func signIn(to app: SeatApp, email: String?) async throws -> NewSignIn {
        throw SeatError("There is no browser to sign in with.")
    }
    public func clearLeftovers() async {}
}

extension SavedSignInStore {
    /// Runs `body`, which puts a new sign-in in place, so that the account's copy is right however it ends.
    ///
    /// The copy of the account in use stays the one the app has until the new one has replaced it: the app
    /// keeps the old one when `body` fails, and what is known about that one still holds. Another account's new
    /// sign-in is saved first, so it is there to change to later.
    func adopt(_ new: NewSignIn, isCurrent: Bool, marks: SavedMarks = SavedMarks(), now: Date, _ body: () async throws -> Void) async throws {
        if !isCurrent {
            do {
                try save(new.app, identity: new.identity, payload: new.payload, now: now)
            } catch {
                throw SeatError("The new sign-in couldn't be saved. \(reason(error))")
            }
        }
        do {
            try await body()
        } catch where isCurrent || (error as? SeatError)?.leftChanged == true {
            // Nothing was saved for later, or the user has to sign in to the app before the menu changes anything.
            throw error
        } catch {
            throw SeatError(reason(error) + " Your sign-in was saved, so you can choose this account later.")
        }
        let copy = SavedSignIn(
            identity: new.identity, savedAt: (try? notes(new.app)[new.account]?.savedAt) ?? now, capturedAt: now, payload: new.payload)
        markUsed(copy, new.app, marks: marks, now: now)
    }
}
