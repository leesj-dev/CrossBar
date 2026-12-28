/// Why a request gets nothing. The page decides by `code`; `text` is for the user.
struct Failure: Error, Equatable {
    var status: Int
    var code: String
    var text: String

    private init(_ status: Int, _ code: String, _ text: String) {
        self.status = status
        self.code = code
        self.text = text
    }

    static let forbiddenHost = Failure(403, "forbidden_host", "This address can't be used for this page.")
    static let unknownPath = Failure(404, "unknown_path", "There is nothing at this address.")
    static let methodNotAllowed = Failure(405, "method_not_allowed", "This can't be done at this address.")
    static let forbiddenOrigin = Failure(403, "forbidden_origin", "This request came from another page.")
    static let notPaired = Failure(401, "not_paired", "This device isn't connected.")
    static let notConnected = Failure(401, "not_paired", "This Mac isn't connected.")
    static let viewOnly = Failure(403, "view_only", "This device can only view.")
    static let tooLarge = Failure(413, "too_large", "This request is too large.")
    static let badRequest = Failure(400, "bad_request", "This request can't be read.")
    static let internalError = Failure(500, "internal", "Something went wrong.")
    static let wrongCode = Failure(403, "wrong_code", "That code isn't right. Check it on your Mac.")
    static let noCode = Failure(410, "no_code", "This code no longer works. Create a new one on your Mac.")
    static let idReused = Failure(409, "id_reused", "This change was already sent.")
    static let starting = Failure(503, "starting", "CrossBar is still starting. Try again in a moment.")
    static let notFound = Failure(404, "not_found", "This isn't there any more.")
    static let notReady = Failure(422, "not_ready", "Sign in to this account on your Mac first.")
    static let busy = Failure(409, "busy", "This app's account is already being changed.")
    static let offline = Failure(409, "offline", "That Mac isn't connected now.")
    static let tooLate = Failure(409, "too_late", "This request is no longer waiting.")
    static let sameMac = Failure(409, "same_mac", "This is the code of this Mac. Enter it on the other one.")
    static let otherVersion = Failure(409, "other_version", "The Macs have different versions of CrossBar. Update it on both.")
    static let macsOff = Failure(403, "macs_off", "Other Macs can't connect to this one.")
    static let alreadyMoving = Failure(409, "moving", "The hub is already being moved.")
    static let oldVersion = Failure(409, "old_version", "Update CrossBar on all your Macs first.")
    static let notMoving = Failure(409, "not_moving", "The hub isn't being moved to this Mac any more.")

    var reply: Reply {
        // Two texts can always be written.
        (try? .json(status, ["code": code, "error": text])) ?? Reply(status: status)
    }
}
