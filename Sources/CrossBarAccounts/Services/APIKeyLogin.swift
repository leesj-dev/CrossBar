import Foundation

struct APIKeyLogin: ProviderLogin {
    let kind: ProviderKind
    let http: any HTTPClient

    func login(prompt: @Sendable (LoginPrompt) async -> Void, pastedCode: AsyncStream<String>) async throws -> (label: String, credential: AccountCredential) {
        var iterator = pastedCode.makeAsyncIterator()
        guard let value = await iterator.next() else { throw LoginError.cancelled }
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw LoginError.invalidCode }
        let account = Account(kind: kind, label: kind.displayName)
        let catalog = await ProviderCatalog(http: http, antigravityUsage: { _ in throw ProviderError.signInExpired(.antigravity) })
        let runtime = await catalog.runtime(for: account, vault: ProvisionalCredentialVault(.apiKey(key)))
        try await runtime.readSnapshot(using: .apiKey(key))
        guard kind == .ollama else { return (kind.displayName, .apiKey(key)) }
        guard let email = await MainActor.run(body: { (runtime.source as? OllamaUsageSource)?.email }) else {
            AppLog.warn(LogTag.auth("ollama"), "account read reported no email, naming the account Ollama")
            return (kind.displayName, .apiKey(key))
        }
        return (email, .apiKey(key))
    }
}
