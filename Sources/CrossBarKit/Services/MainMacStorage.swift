import CrossBarAccounts
import CrossBarLink
import Foundation
import os

/// Keeps the connection to the main Mac: the token in the Keychain, and the rest in the settings, so the Keychain is
/// only read on a Mac that is connected to another.
struct MainMacStorage {
    static let key = "crossbar.link.mainMac"
    static let service = "io.github.leesj-dev.crossbar.main-mac"

    struct Saved: Codable, Sendable {
        var origin: String
        var id: UUID
        var name: String
    }

    let defaults: UserDefaults
    let load: @Sendable (UUID) throws -> Data?
    let save: @Sendable (Data, UUID) throws -> Void
    let delete: @Sendable (UUID) throws -> Void

    static func keychain(_ defaults: UserDefaults) -> MainMacStorage {
        let items = KeychainItems(service: service)
        return MainMacStorage(defaults: defaults, load: { try items.load($0) }, save: { try items.save($0, for: $1) }, delete: { try items.delete($0) })
    }

    /// Forgets the token with the app.
    static func memory(_ defaults: UserDefaults) -> MainMacStorage {
        let tokens = OSAllocatedUnfairLock<[UUID: Data]>(initialState: [:])
        return MainMacStorage(
            defaults: defaults, load: { id in tokens.withLock { $0[id] } }, save: { data, id in tokens.withLock { $0[id] = data } },
            delete: { id in tokens.withLock { $0[id] = nil } })
    }

    var saved: Saved? { defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } }

    /// With an empty token when the Keychain has none: the main Mac refuses it, and the user connects again.
    @MainActor
    func read(_ saved: Saved) async throws -> MainMac {
        let data = try await Task.detached { [load] in try load(saved.id) }.value
        let token = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        return MainMac(origin: saved.origin, id: saved.id.uuidString.lowercased(), name: saved.name, token: token)
    }

    func write(_ main: MainMac) throws {
        guard let id = UUID(uuidString: main.id) else { throw MainMacError("CrossBar can't read that Mac's answer. Update CrossBar on both Macs.") }
        try save(Data(main.token.utf8), id)
        defaults.set(try JSONEncoder().encode(Saved(origin: main.origin, id: id, name: main.name)), forKey: Self.key)
    }

    /// Forgets the one before, whose token is the same when the hub has moved.
    func replace(with main: MainMac) throws {
        let before = saved?.id
        try write(main)
        if let before, before != saved?.id { try? delete(before) }
    }

    func remove() {
        guard let saved else { return }
        defaults.removeObject(forKey: Self.key)
        do { try delete(saved.id) } catch { AppLog.warn(.link, "the main Mac's token could not be deleted from the Keychain") }
    }
}
