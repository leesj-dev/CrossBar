import CrossBarSystem
import Foundation

package enum ProviderAuthMethod: Sendable, Hashable {
    case oauth
    case apiKey(keyPage: URL)
    case organizationToken
}

package enum ProviderKind: String, Codable, CaseIterable, Sendable {
    case claude
    case codex
    case cursor
    case amp
    case antigravity
    case capy
    case copilot
    case devin
    case grok
    case muse
    case ollama
    case opencodeGo = "opencode"
    case openrouter
    case vercel
    case zai

    /// Whether every pass reads the limits. Reading Antigravity's runs its CLI for seconds, so that is done when asked
    /// for, and by a pass only after new use.
    package var refreshesAutomatically: Bool { self != .antigravity }

    package var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "ChatGPT"
        case .cursor: "Grok Build"
        case .amp: "Amp"
        case .antigravity: "Antigravity"
        case .capy: "Capy"
        case .copilot: "Copilot"
        case .devin: "Devin"
        case .grok: "Grok"
        case .muse: "Muse Code"
        case .ollama: "Ollama"
        case .opencodeGo: "OpenCode"
        case .openrouter: "OpenRouter"
        case .vercel: "Vercel"
        case .zai: "Z.ai"
        }
    }

    /// The name CrossBar 0.1 showed, which a saved account name can still carry.
    var formerName: String? {
        switch self {
        case .cursor: "Cursor"
        default: nil
        }
    }

    var defaultAccountName: String { "\(displayName) Account" }

    package func accountName(_ label: String) -> String {
        label == defaultAccountName || label == formerName.map { "\($0) Account" } ? defaultAccountName : label
    }

    var links: [ProviderLink] {
        switch self {
        case .claude: [.init(label: "Status Page", url: URL(string: "https://status.claude.com/")!),
                       .init(label: "Usage Dashboard", url: URL(string: "https://claude.ai/settings/usage")!)]
        case .codex: [.init(label: "Status Page", url: URL(string: "https://status.openai.com/")!),
                      .init(label: "Usage Dashboard", url: URL(string: "https://chatgpt.com/settings/usage")!)]
        case .cursor: [.init(label: "Status Page", url: URL(string: "https://status.cursor.com/")!),
                       .init(label: "Usage Dashboard", url: URL(string: "https://www.cursor.com/dashboard")!)]
        case .amp: [.init(label: "Usage Dashboard", url: URL(string: "https://ampcode.com/settings")!)]
        case .antigravity: []
        case .capy: [.init(label: "Usage Dashboard", url: URL(string: "https://capy.ai/settings/org/usage")!)]
        case .copilot: [.init(label: "Status Page", url: URL(string: "https://www.githubstatus.com/")!),
                        .init(label: "Usage Dashboard", url: URL(string: "https://github.com/settings/billing")!)]
        case .devin: [.init(label: "Usage Dashboard", url: URL(string: "https://app.devin.ai/settings/plans")!)]
        case .grok: [.init(label: "Usage Dashboard", url: URL(string: "https://grok.com/?_s=usage")!)]
        case .muse: [.init(label: "Usage Dashboard", url: URL(string: "https://dev.meta.ai/usage")!)]
        case .ollama: [.init(label: "Usage Dashboard", url: URL(string: "https://ollama.com/settings")!),
                       .init(label: "API Keys", url: URL(string: "https://ollama.com/settings/keys")!)]
        case .opencodeGo: [.init(label: "Status Page", url: URL(string: "https://status.opencode.ai/")!),
                           .init(label: "Usage Dashboard", url: URL(string: "https://opencode.ai/console")!)]
        case .openrouter: [.init(label: "Status Page", url: URL(string: "https://status.openrouter.ai/")!),
                           .init(label: "Usage Dashboard", url: URL(string: "https://openrouter.ai/activity")!),
                           .init(label: "Credits", url: URL(string: "https://openrouter.ai/settings/credits")!)]
        case .vercel: [.init(label: "Status Page", url: URL(string: "https://www.vercel-status.com/")!),
                       .init(label: "Usage Dashboard", url: VercelUsageClient.tokenPassPage)]
        case .zai: [.init(label: "Usage Dashboard", url: URL(string: "https://z.ai/manage-apikey/coding-plan/personal/my-plan")!),
                    .init(label: "API Keys", url: URL(string: "https://z.ai/manage-apikey/apikey-list")!)]
        }
    }

    package var authMethods: [ProviderAuthMethod] {
        switch self {
        case .claude, .codex, .cursor, .amp, .antigravity, .devin, .grok, .muse: [.oauth]
        case .capy: [.apiKey(keyPage: URL(string: "https://capy.ai/settings/api")!)]
        case .copilot: [.oauth, .organizationToken]
        case .ollama: [.apiKey(keyPage: URL(string: "https://ollama.com/settings/keys")!)]
        case .opencodeGo: [.oauth, .apiKey(keyPage: URL(string: "https://opencode.ai/console")!)]
        case .openrouter: [.apiKey(keyPage: URL(string: "https://openrouter.ai/settings/management-keys")!)]
        case .vercel: [.oauth, .apiKey(keyPage: VercelUsageClient.apiKeysPage)]
        case .zai: [.apiKey(keyPage: URL(string: "https://z.ai/manage-apikey/apikey-list")!)]
        }
    }
}

package struct Account: Codable, Identifiable, Hashable, Sendable {
    package let id: UUID
    package let kind: ProviderKind
    package var label: String
    /// A Copilot organization account carries the login whose billing its token reads; every other
    /// account has none.
    package let organization: String?
    /// A Copilot account signed in on GitHub Enterprise Cloud carries its GHE.com domain; a github.com
    /// account, like every other account, has none.
    package let domain: String?
    var antigravityProfile: AntigravityProfile?
    let addedAt: Date
    /// True for a paused account, which keeps its place, name, settings, and sign-in but isn't read or shown. Nil
    /// otherwise, so lists saved before the switch existed still read.
    var isPaused: Bool?
    package var isEnabled: Bool { isPaused != true }

    /// Sign In Again always uses the Console for OpenCode, even when the saved credential is a Go key.
    package var authMethod: ProviderAuthMethod {
        organization != nil ? .organizationToken : kind.authMethods[0]
    }

    package var cardID: String {
        "\(kind.rawValue)@\(id.uuidString.lowercased().prefix(8))"
    }

    init(
        id: UUID = UUID(), kind: ProviderKind, label: String, organization: String? = nil, domain: String? = nil,
        antigravityProfile: AntigravityProfile? = nil, addedAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.organization = organization
        self.domain = domain
        self.antigravityProfile = antigravityProfile
        self.addedAt = addedAt
    }
}

package struct OAuthTokens: Codable, Sendable, Equatable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var extras: [String: String] = [:]

    static let identityKey = "account_identity"

    static let refreshMargin: TimeInterval = 5 * 60

    func needsRefresh(at now: Date, within margin: TimeInterval = Self.refreshMargin) -> Bool {
        guard refreshToken != nil, let expiresAt else { return false }
        return expiresAt <= now.addingTimeInterval(margin)
    }
}

package struct AntigravityProfile: Codable, Hashable, Sendable {
    package let id: UUID
    let email: String?
}

package enum AccountCredential: Codable, Sendable, Equatable {
    case oauth(OAuthTokens)
    case apiKey(String)
    case antigravity(AntigravityProfile)

    package var signInIdentity: String? {
        switch self {
        case .oauth(let tokens): tokens.extras[OAuthTokens.identityKey]
        case .antigravity(let profile): profile.email?.lowercased()
        case .apiKey: nil
        }
    }

    var identity: String? {
        if case .apiKey(let key) = self {
            return "key:" + sha256Hex(Data(key.utf8))
        }
        return signInIdentity
    }

    private var chatGPTAccountID: String? {
        guard case .oauth(let tokens) = self else { return nil }
        return tokens.extras["chatgpt_account_id"]
    }

    /// Whether anything in the sign-in tells which account it belongs to.
    package var namesAnAccount: Bool { signInIdentity != nil || chatGPTAccountID != nil }

    /// False when either doesn't tell. A ChatGPT sign-in without an email has no identity, only the account's id. The
    /// members of a workspace share that id, so the same one is no proof.
    package func isOfAnotherAccount(than other: AccountCredential) -> Bool {
        if let id = chatGPTAccountID, let otherID = other.chatGPTAccountID, id != otherID { return true }
        guard let identity = signInIdentity, let otherIdentity = other.signInIdentity else { return false }
        return identity != otherIdentity
    }
}
