import Foundation

package struct AccountSnapshotCache {
    private struct Payload: Codable {
        var snapshots: [String: AccountSnapshot]
    }

    private let userDefaults: UserDefaults
    var logLevel: LogLevelSetting { .saved(in: userDefaults) }
    private let storageKey: String

    package init(userDefaults: UserDefaults, storageKey: String = "crossbar.providerSnapshots.v12") {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
    }

    package func load(for cards: [AccountCard]) -> [String: AccountSnapshot] {
        let snapshots = load()
        return cards.reduce(into: [:]) { result, card in
            guard !card.needsAntigravitySignIn, let snapshot = snapshots[card.id],
                  snapshot.antigravityProfileID == card.antigravityProfileID else { return }
            result[card.id] = snapshot
        }
    }

    func load() -> [String: AccountSnapshot] {
        guard let data = userDefaults.data(forKey: storageKey) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(Payload.self, from: data).snapshots
        } catch {
            AppLog.warn(.cache, "cache decode failed, dropping stored snapshots: \(error.localizedDescription)", setting: logLevel)
            return [:]
        }
    }

    package func save(_ snapshots: [String: AccountSnapshot]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            userDefaults.set(try encoder.encode(Payload(snapshots: snapshots)), forKey: storageKey)
        } catch {
            AppLog.warn(.cache, "encode failed, snapshot not persisted: \(error.localizedDescription)", setting: logLevel)
        }
    }
}
