import Foundation

/// Seconds on both sides of the link. Leave time after a long poll for the next request, and after a change
/// or move for its answer to reach the app. Earlier versions still use these deadlines.
package enum MacTiming {
    package static let news = 25
    package static let online = news + 15
    package static let request = 30
    /// The web page allows 160 seconds for refresh and 210 seconds for a change.
    package static let refresh = 150
    package static let change = 180
    package static let changeAnswer = change + 40
    package static let move = 300
    package static let moveAnswer = move + 30
    package static let report = 60
}

package enum MacCode {
    package static let moved = "moved"
    package static let forbiddenHost = "forbidden_host"
    package static let unknownPath = "unknown_path"
    package static let methodNotAllowed = "method_not_allowed"
    package static let forbiddenOrigin = "forbidden_origin"
    package static let tooLarge = "too_large"
    package static let requestTimeout = "request_timeout"
    package static let badRequest = "bad_request"
    package static let internalError = "internal"
    package static let wrongCode = "wrong_code"
    package static let noCode = "no_code"
    package static let idReused = "id_reused"
    package static let starting = "starting"
    package static let notFound = "not_found"
    package static let notReady = "not_ready"
    package static let busy = "busy"
    package static let offline = "offline"
    package static let tooLate = "too_late"
    package static let sameMac = "same_mac"
    package static let otherVersion = "other_version"
    package static let macsOff = "macs_off"
    package static let alreadyMoving = "moving"
    package static let oldVersion = "old_version"
    package static let notMoving = "not_moving"
    package static let notPaired = "not_paired"
}

package enum MacAPI {
    package struct Mac: Codable {
        package var id: String
        package var name: String

        package init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    package struct Pair: Codable {
        package var `protocol` = LinkProtocol.version
        package var code: String
        package var mac: Mac
        package var named_at: Int?

        package init(code: String, mac: Mac, named_at: Int? = nil) {
            self.code = code
            self.mac = mac
            self.named_at = named_at
        }
    }

    package struct Paired: Codable {
        package var token: String
        package var mac: Mac

        package init(token: String, mac: Mac) {
            self.token = token
            self.mac = mac
        }
    }

    package struct Invitation: Codable {
        package var code: String
        package var expires_at: Int

        package init(code: String, expires_at: Int) {
            self.code = code
            self.expires_at = expires_at
        }
    }

    package struct Rename: Codable {
        package var mac: String
        package var name: String

        package init(mac: String, name: String) {
            self.mac = mac
            self.name = name
        }
    }

    package struct Move: Codable {
        package var mac: String

        package init(mac: String) {
            self.mac = mac
        }
    }

    package struct Offer: Codable {
        package var origin: String
        package var token: String

        package init(origin: String, token: String) {
            self.origin = origin
            self.token = token
        }
    }

    package struct GiveUp: Codable {
        package var message: String

        package init(message: String) {
            self.message = message
        }
    }

    package struct Hub: Codable {
        package var id: String
        package var name: String
        package var origin: String

        package init(id: String, name: String, origin: String) {
            self.id = id
            self.name = name
            self.origin = origin
        }
    }

    package struct Refusal: Codable {
        package var code: String
        package var error: String
        package var hub: Hub?

        package init(code: String, error: String, hub: Hub? = nil) {
            self.code = code
            self.error = error
            self.hub = hub
        }

        package init?(_ body: Data) {
            guard let refusal = try? JSONDecoder().decode(Self.self, from: body) else { return nil }
            self = refusal
        }
    }

    package struct Progress: Codable, Equatable {
        package static let started = Progress(status: "started")
        private let status: String
    }
}
