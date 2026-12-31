import CrossBarMessages
import Foundation

/// Why a request gets nothing. The page decides by `code`; `text` is for the user.
struct Failure: LocalizedError, Equatable {
    var errorDescription: String? { text }
    var status: Int
    var code: String
    var text: String

    private init(_ status: Int, _ code: String, _ text: String) {
        self.status = status
        self.code = code
        self.text = text
    }

    static let forbiddenHost = Failure(403, MacCode.forbiddenHost, "This address can't be used for this page.")
    static let unknownPath = Failure(404, MacCode.unknownPath, "There is nothing at this address.")
    static let methodNotAllowed = Failure(405, MacCode.methodNotAllowed, "This can't be done at this address.")
    static let forbiddenOrigin = Failure(403, MacCode.forbiddenOrigin, "This request came from another page.")
    static let notAllowed = Failure(403, "not_allowed", "Open this page from a device signed in to the same Tailscale account as the Mac.")
    static let notConnected = Failure(401, MacCode.notPaired, "This Mac isn't connected.")
    static let viewOnly = Failure(403, "view_only", "This device can only view.")
    static let tooLarge = Failure(413, MacCode.tooLarge, "This request is too large.")
    static let requestTimeout = Failure(408, MacCode.requestTimeout, "This request took too long.")
    static let badRequest = Failure(400, MacCode.badRequest, "This request can't be read.")
    static let internalError = Failure(500, MacCode.internalError, "Something went wrong.")
    static let wrongCode = Failure(403, MacCode.wrongCode, "That code isn't right. Check it on your Mac.")
    static let noCode = Failure(410, MacCode.noCode, "This code no longer works. Create a new one on your Mac.")
    static let idReused = Failure(409, MacCode.idReused, "This change was already sent.")
    static let starting = Failure(503, MacCode.starting, "CrossBar is still starting. Try again in a moment.")
    static let notFound = Failure(404, MacCode.notFound, "This isn't there any more.")
    static let notReady = Failure(422, MacCode.notReady, "Sign in to this account on your Mac first.")
    static let busy = Failure(409, MacCode.busy, "This app's account is already being changed.")
    static let offline = Failure(409, MacCode.offline, "That Mac isn't connected now.")
    static let tooLate = Failure(409, MacCode.tooLate, "This request is no longer waiting.")
    static let sameMac = Failure(409, MacCode.sameMac, "This is the code of this Mac. Enter it on the other one.")
    static let otherVersion = Failure(409, MacCode.otherVersion, "The Macs have different versions of CrossBar. Update it on both.")
    static let macsOff = Failure(403, MacCode.macsOff, "Other Macs can't connect to this one.")
    static let alreadyMoving = Failure(409, MacCode.alreadyMoving, "The hub is already being moved.")
    static let oldVersion = Failure(409, MacCode.oldVersion, "Update CrossBar on all your Macs first.")
    static let notMoving = Failure(409, MacCode.notMoving, "The hub isn't being moved to this Mac any more.")

    var reply: Reply {
        (try? .json(status, MacAPI.Refusal(code: code, error: text))) ?? Reply(status: status)
    }
}
