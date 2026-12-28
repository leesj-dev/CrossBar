import AppKit
import Foundation
import Observation

/// A row of the provider list: a provider to sign in to.
enum AddAccountChoice: Hashable {
    case provider(ProviderKind)

    static var all: [AddAccountChoice] {
        ProviderKind.allCases.map(AddAccountChoice.provider)
    }
}

@MainActor
@Observable
final class AddAccountFlow {
    var selection: AddAccountChoice?
    var apiKey = ""
    var accountName = ""
    var pastedCode = ""
    var organization = ""
    /// The address typed into Copilot's Domain step.
    var domain = "" {
        didSet { if isEnteringDomain, domain != oldValue { errorMessage = nil } }
    }
    private(set) var provider: ProviderKind?
    private(set) var method: ProviderAuthMethod?
    /// Where a Copilot sign-in goes, once its Domain step is done or the account being signed in again saved it.
    private(set) var gitHubDomain: GitHubDomain?
    private(set) var prompt: LoginPrompt?
    private(set) var isWorking = false
    private(set) var errorMessage: String?
    private(set) var isFinished = false
    /// The Claude account just added, while the sheet offers to sign the Claude app in to it too.
    private(set) var claudeAppAccountName: String?
    private var claudeAppIdentity: String?

    private let store: AccountStore
    private let openURL: (URL) -> Void
    private let login: (ProviderKind, ProviderAuthMethod, String, GitHubDomain) -> any ProviderLogin
    private let replaceCredential: @MainActor (AccountCredential, String) async throws -> Void
    private let claudeAppNeedsSignIn: @MainActor (_ identity: String) async -> Bool
    private let openClaudeAppSignIn: @MainActor (_ identity: String) async throws -> Void
    private let accountSignedInAgain: Account?
    private var task: Task<Void, Never>?
    private var codeInput: AsyncStream<String>.Continuation?

    var isSigningInAgain: Bool { accountSignedInAgain != nil }

    init(
        store: AccountStore,
        openURL: @escaping (URL) -> Void = { _ = NSWorkspace.shared.open($0) },
        login: @escaping (ProviderKind, ProviderAuthMethod, String, GitHubDomain) -> any ProviderLogin
            = ProviderLoginCatalog.login(for:method:organization:domain:),
        replaceCredential: @escaping @MainActor (AccountCredential, String) async throws -> Void = { _, _ in },
        claudeAppNeedsSignIn: @escaping @MainActor (_ identity: String) async -> Bool = { _ in false },
        openClaudeAppSignIn: @escaping @MainActor (_ identity: String) async throws -> Void = { _ in },
        signingInAgainTo account: Account? = nil
    ) {
        self.store = store
        self.openURL = openURL
        self.login = login
        self.replaceCredential = replaceCredential
        self.claudeAppNeedsSignIn = claudeAppNeedsSignIn
        self.openClaudeAppSignIn = openClaudeAppSignIn
        accountSignedInAgain = account
        if let account {
            selection = .provider(account.kind)
            provider = account.kind
            method = account.authMethod
            gitHubDomain = GitHubDomain(saved: account.domain)
        }
    }

    var canAddKey: Bool {
        !apiKey.trimmed.isEmpty && !isWorking && (method != .organizationToken || !organization.trimmed.isEmpty)
    }
    var hasPastedCode: Bool { !pastedCode.trimmed.isEmpty }
    var canSubmitCode: Bool { hasPastedCode && codeInput != nil }
    var isCodeSubmitted: Bool { isWorking && prompt != nil && codeInput == nil }
    /// Copilot's own sign-in first asks for the domain: blank for github.com, or a GHE.com address.
    var isEnteringDomain: Bool { provider == .copilot && method == .oauth && gitHubDomain == nil }
    var canChangeDomain: Bool { provider == .copilot && method == .oauth && !isSigningInAgain }

    func choose(_ kind: ProviderKind) {
        selection = .provider(kind)
        provider = kind
        if kind.authMethods.count == 1 { choose(kind.authMethods[0]) }
    }

    func choose(_ method: ProviderAuthMethod) {
        self.method = method
        if method == .oauth, !isEnteringDomain { signIn() }
    }

    func continueToSignIn() {
        guard let parsed = GitHubDomain(parsing: domain) else {
            AppLog.warn(LogTag.auth("copilot"), "the entered domain is not a GHE.com address")
            errorMessage = GitHubDomain.invalidMessage
            return
        }
        errorMessage = nil
        gitHubDomain = parsed
        signIn()
    }

    /// Back to the Domain step, keeping what was typed.
    func changeDomain() {
        gitHubDomain = nil
        errorMessage = nil
    }

    /// Starts once the sheet shows: creating a flow must not open a browser.
    func startSigningInAgain() {
        guard isSigningInAgain, prompt == nil, !isWorking else { return }
        signIn()
    }

    func signIn() {
        guard let provider, let method else { return }
        let (input, continuation) = AsyncStream.makeStream(of: String.self)
        codeInput = continuation
        pastedCode = ""
        run(provider, method, input: input)
    }

    func openBrowser() {
        switch prompt {
        case .browser(let url, _): openURL(url)
        case .deviceCode(_, let url): openURL(url)
        case nil: break
        }
    }

    func submitCode() {
        guard canSubmitCode else { return }
        codeInput?.yield(pastedCode)
        codeInput?.finish()
        codeInput = nil
    }

    func addKey() {
        guard let provider, let method, canAddKey else { return }
        let (input, continuation) = AsyncStream.makeStream(of: String.self)
        continuation.yield(apiKey)
        continuation.finish()
        run(provider, method, input: input)
    }

    func back() {
        cancel()
        provider = nil
        method = nil
        gitHubDomain = nil
        prompt = nil
        errorMessage = nil
        isWorking = false
        apiKey = ""
        accountName = ""
        organization = ""
        domain = ""
        pastedCode = ""
    }

    func cancel() {
        task?.cancel()
        task = nil
        codeInput?.finish()
        codeInput = nil
    }

    private func run(_ kind: ProviderKind, _ method: ProviderAuthMethod, input: AsyncStream<String>) {
        task?.cancel()
        prompt = nil
        errorMessage = nil
        isWorking = true
        let organization = method == .organizationToken ? organization.trimmed : nil
        let gitHubDomain = gitHubDomain
        let login = login(kind, method, organization ?? "", gitHubDomain ?? .github)
        task = Task {
            do {
                let result = try await login.login(
                    prompt: { prompt in await self.show(prompt) },
                    pastedCode: input
                )
                defer { store.finishSignIn(result.credential, cli: (login as? AntigravityLogin)?.cli) }
                guard !Task.isCancelled else { return }
                if let accountSignedInAgain {
                    try await replaceCredential(result.credential, accountSignedInAgain.cardID)
                    guard !Task.isCancelled else { return }
                    finish()
                } else {
                    try await save(result, for: kind, organization: organization, domain: gitHubDomain?.saved)
                }
            } catch {
                guard !Task.isCancelled else { return }
                fail(error.localizedDescription)
            }
        }
    }

    private func show(_ prompt: LoginPrompt) {
        guard !Task.isCancelled else { return }
        self.prompt = prompt
        if provider != .antigravity, case .browser(let url, _) = prompt { openURL(url) }
    }

    private func save(
        _ result: (label: String, credential: AccountCredential), for kind: ProviderKind, organization: String?, domain: String?
    ) async throws {
        try store.checkForDuplicate(result.credential, kind: kind, organization: organization)
        let name = accountName.trimmed
        let account = store.add(
            kind: kind, label: name.isEmpty ? result.label : name, organization: organization, domain: domain,
            credential: result.credential
        )
        guard store.accounts.contains(where: { $0.id == account.id }) else {
            return fail(store.lastError ?? "The account could not be saved.")
        }
        // The browser's sign-in leaves no session in the Claude app, which has to sign in once itself.
        if kind == .claude, let identity = result.credential.signInIdentity, await claudeAppNeedsSignIn(identity) {
            codeInput?.finish()
            codeInput = nil
            isWorking = false
            claudeAppIdentity = identity
            claudeAppAccountName = account.label
        } else {
            finish()
        }
    }

    func signInToClaudeApp() {
        guard let claudeAppIdentity, !isWorking else { return }
        errorMessage = nil
        isWorking = true
        task = Task {
            do {
                try await openClaudeAppSignIn(claudeAppIdentity)
                finish()
            } catch {
                isWorking = false
                errorMessage = error.localizedDescription
            }
        }
    }

    /// The account stays added for its usage limits; the Claude app keeps the account it is on.
    func skipClaudeApp() { finish() }

    private func finish() {
        codeInput?.finish()
        codeInput = nil
        isWorking = false
        isFinished = true
    }

    private func fail(_ message: String) {
        codeInput?.finish()
        codeInput = nil
        prompt = nil
        isWorking = false
        errorMessage = message
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
